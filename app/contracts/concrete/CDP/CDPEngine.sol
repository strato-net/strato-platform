// CDPEngine
// - Core CDP logic for multi-collateral USDST mint/burn
// - Accrues stability fee via rateAccumulator (RAY); all debt reads use scaledDebt * rate / RAY
// - Liquidation with direct seize (no auctions)
// - Fees: split between FeeCollector and CDPReserve (feeToReserveBps)
// - UPDATED: Per-asset minCR (minCR). User actions (borrow/withdraw) must keep CR ≥ minCR.
//            minCR is stored per asset in CollateralConfig and must be ≥ liquidationRatio.

import "./CDPVault.sol";
import "../Tokens/Token.sol";
import "../Tokens/TokenFactory.sol";
import "../Lending/PriceOracle.sol";
import "./CDPRegistry.sol";
import "../Admin/AdminRegistry.sol";
import "../Admin/FeeCollector.sol";
import "./CDPReserve.sol";

import "../../abstract/ERC20/access/Ownable.sol";

contract record CDPEngine is Ownable {
    // Registry and shared components resolved from the registry
    CDPRegistry public registry;
    // Resolve Token, TokenFactory, and FeeCollector via registry at call time

    // Per‑asset configuration (see setCollateralAssetParams)
    struct CollateralConfig {
        uint liquidationRatio;          // WAD (e.g. 1.50e18)
        uint minCR;                     // WAD (e.g. 1.60e18) — action gate CR (must be ≥ liquidationRatio)
        uint liquidationPenaltyBps;     // 10000 = 100%
        uint closeFactorBps;            // 10000 = 100%
        uint stabilityFeeRate;          // per‑second factor (RAY)
        uint debtFloor;                 // minimum debt per vault (USD 1e18)
        uint debtCeiling;               // asset debt ceiling (USD 1e18)
        uint unitScale;                 // 10**decimals(); derived at first listing, never admin-typed (see resyncUnitScale)
        bool isPaused;                  // asset pause switch (all ops)
    }

    // Per‑asset global state
    struct CollateralGlobalState {
        uint rateAccumulator;   // RAY (>= RAY)
        uint lastAccrual;       // timestamp
        uint totalScaledDebt;   // sum of normalized principal (scaledDebt) across vaults
    }

    // Per‑vault state keyed by (user, asset)
    struct Vault {
        uint collateral;  // raw token units
        uint scaledDebt;  // index‑denominated debt
    }

    mapping(address => CollateralConfig) public record collateralConfigs;
    mapping(address => CollateralGlobalState) public record collateralGlobalStates;
    mapping(address => mapping(address => Vault)) public record vaults; // user => asset => vault

    bool public globalPaused;
    uint public RAY = 1e27;
    uint public WAD = 1e18;
    mapping(address => bool) public record isSupportedAsset;

    uint256 public feeToReserveBps; // portion of feeUSD sent to CDPReserve (0..10000)
    uint public priceMaxAge; // seconds; 0 turns the stale-price check off

    event FeeToReserveBpsSet(uint256 oldBps, uint256 newBps);
    event FeesRouted(address indexed asset, uint256 toReserve, uint256 toCollector);
    event PriceMaxAgeSet(uint oldMaxAge, uint newMaxAge);

    // ─────────────── Events ───────────────
    event CollateralConfigured(
        address indexed asset,
        uint liquidationRatio,
        uint minCR,
        uint liquidationPenaltyBps,
        uint closeFactorBps,
        uint stabilityFeeRate,
        uint debtFloor,
        uint debtCeiling,
        uint unitScale,
        bool pause
    );
    event UnitScaleResynced(address indexed asset, uint oldUnitScale, uint newUnitScale);

    event Accrued(
        address indexed asset,
        uint oldRate,
        uint newRate,
        uint deltaTime,
        uint totalScaledDebt
    );

    event Deposited(address indexed owner, address indexed asset, uint amount);
    event Withdrawn(address indexed owner, address indexed asset, uint amount);

    event USDSTMinted(
        address indexed owner,
        address indexed asset,
        uint amountUSD,
        uint totalScaledDebt,
        uint rateAccumulator
    );

    event USDSTBurned(
        address indexed owner,
        address indexed asset,
        uint amountUSD,
        uint totalScaledDebt,
        uint rateAccumulator
    );

    event LiquidationExecuted(
        address indexed borrower,
        address indexed asset,
        uint debtBurnedUSD,
        uint penaltyUSD,
        uint collateralOut,
        address indexed liquidator,
        uint remainingDebtUSD,
        uint rateAccumulator
    );
    event Paused(address indexed asset, bool isPaused);
    event PausedGlobal(bool isPaused);

    event VaultUpdated(
        address indexed user,
        address indexed asset,
        uint collateral,
        uint scaledDebt
    );

    event RegistryUpdated(address indexed oldRegistry, address indexed newRegistry);

    // ───────────────────────── Registry Access Helpers ──────────────────────
    function _cdpVault() internal view returns (CDPVault) { return registry.cdpVault(); }
    function _cdpPriceOracle() internal view returns (PriceOracle) { return registry.priceOracle(); }
    function _usdst() internal view returns (Token) { return Token(address(registry.usdst())); }
    function _tokenFactory() internal view returns (TokenFactory) { return TokenFactory(address(registry.tokenFactory())); }
    function _feeCollector() internal view returns (FeeCollector) { return FeeCollector(address(registry.feeCollector())); }
    function _cdpReserve() internal view returns (CDPReserve) { return registry.cdpReserve(); }
    function _mintUSDST(address to, uint amount) internal {
        Token usdst = _usdst();
        AdminRegistry(usdst.owner()).castVoteOnIssue(address(usdst), "mint", to, amount);
    }
    function _burnUSDST(address from, uint amount) internal {
        Token usdst = _usdst();
        AdminRegistry(usdst.owner()).castVoteOnIssue(address(usdst), "burn", from, amount);
    }
    function _requireUsdstOperational() internal view {
        Token usdst = _usdst();
        require(!usdst.paused(), "CDPEngine: USDST paused");
        require(_tokenFactory().isTokenActive(address(usdst)), "CDPEngine: USDST inactive");
    }

    // ─────────────────────────── Access Modifiers ───────────────────────────
    modifier whenNotPaused(address asset) {
        require(!globalPaused, "CDPEngine: global pause");
        require(!collateralConfigs[asset].isPaused, "CDPEngine: asset paused");
        _;
    }

    modifier onlyKnownAsset(address asset) {
        require(isSupportedAsset[asset], "unsupported"); _;
    }

    modifier onlyActiveAsset(address asset) {
        require(isSupportedAsset[asset], "unsupported");
        require(_tokenFactory().isTokenActive(asset), "inactive");
        _;
    }

    // ─────────────────────────────── Constructor ─────────────────────────────
    constructor(address initialOwner) Ownable(initialOwner) { }

    function initialize(address _registry) external onlyOwner {
        // @dev important: must be set here for proxied instances; ensure consistency with desired initial values
        RAY = 1e27;
        WAD = 1e18;

        require(_registry != address(0), "CDPEngine: invalid registry");
        registry = CDPRegistry(_registry);
    }

    /**
     * @notice Update registry reference and resync dependent addresses
     * @dev Must be called after wiring the registry to ensure cached references are set
     */
    function setRegistry(address _registry) external onlyOwner {
        require(_registry != address(0), "CDPEngine: invalid registry");
        address old = address(registry);
        registry = CDPRegistry(_registry);
        emit RegistryUpdated(old, _registry);
    }

    function setFeeToReserveBps(uint256 newBps) external onlyOwner {
        require(newBps <= 10000, "fee bps > 10000");
        uint256 old = feeToReserveBps;
        feeToReserveBps = newBps;
        emit FeeToReserveBpsSet(old, newBps);
    }

    function setPriceMaxAge(uint newMaxAge) external onlyOwner {
        uint old = priceMaxAge;
        priceMaxAge = newMaxAge;
        emit PriceMaxAgeSet(old, newMaxAge);
    }

    function _requireFreshPrice(uint updatedAt) internal view {
        require(priceMaxAge == 0 || block.timestamp <= updatedAt + priceMaxAge, "CDPEngine: stale price");
    }

    /**
     * @notice Internal helper to route fees between Reserve and FeeCollector
     * @dev Mints USDST fees and splits according to feeToReserveBps
     * @param asset The collateral asset (for event logging)
     * @param feeUSD The total fee amount to route
     */
    function _routeFees(address asset, uint256 feeUSD) internal {
        if (feeUSD > 0) {
            // Simple two-way split: Reserve vs FeeCollector
            uint256 toReserve   = (feeUSD * feeToReserveBps) / 10000;
            uint256 toCollector = feeUSD - toReserve;

            if (toReserve > 0) _mintUSDST(address(_cdpReserve()), toReserve);
            if (toCollector > 0) _mintUSDST(address(_feeCollector()), toCollector);

            emit FeesRouted(asset, toReserve, toCollector);
        }
    }

    // ───────────────────────────── User Actions ──────────────────────────────
    /**
     * @notice Deposit collateral from msg.sender into their vault
     * @dev Pulls tokens via transferFrom into CDPVault custody; emits Deposited and VaultUpdated
     */
    function deposit(address asset, uint amount) external onlyActiveAsset(asset) {
        require(amount > 0, "CDPEngine: Invalid amount");
        // Move collateral into vault custody and update in-memory vault balance
        _cdpVault().deposit(msg.sender, asset, amount);
        vaults[msg.sender][asset].collateral += amount;
        emit Deposited(msg.sender, asset, amount);
        emit VaultUpdated(msg.sender, asset, vaults[msg.sender][asset].collateral, vaults[msg.sender][asset].scaledDebt);
    }

    /**
     * @notice Withdraw explicit amount of collateral; requires CR ≥ minCR when debt > 0
     * @dev Accrues first; reverts if resulting CR would fall below threshold
     */
    function withdraw(address asset, uint amount) external onlyKnownAsset(asset) whenNotPaused(asset) {
        require(amount > 0, "CDPEngine: Invalid amount");
        Vault storage vault = vaults[msg.sender][asset];
        require(vault.collateral >= amount, "CDPEngine: Insufficient collateral");
        // Always accrue before reading debt/CR sensitive values
        _accrue(asset);
        // Optimistically reduce collateral, then validate CR if debt remains
        vault.collateral -= amount;
        if (vault.scaledDebt > 0) {
            uint crAfter = collateralizationRatio(msg.sender, asset);
            require(crAfter >= collateralConfigs[asset].minCR, "CDPEngine: below min CR");
        }
        // Perform custody move after checks
        _cdpVault().withdraw(msg.sender, asset, amount);
        emit Withdrawn(msg.sender, asset, amount);
        emit VaultUpdated(msg.sender, asset, vault.collateral, vault.scaledDebt);
    }

    /**
     * @notice Withdraw maximum safe collateral while preserving CR ≥ minCR
     * @dev Applies a +1 wei buffer when there is outstanding debt to avoid edge rounding
     * @return maxAmount The amount withdrawn
     */
    function withdrawMax(address asset) external onlyKnownAsset(asset) whenNotPaused(asset) returns (uint maxAmount) {
        // Accrue to get an up-to-date rateAccumulator before computing debt
        _accrue(asset);
        Vault storage vault = vaults[msg.sender][asset];
        uint debt = (vault.scaledDebt * collateralGlobalStates[asset].rateAccumulator) / RAY;
        if (debt == 0) {
            // No debt: user can withdraw all collateral
            maxAmount = vault.collateral;
        } else {
            // Compute collateral required to keep CR >= minCR
            (uint price, uint timestamp) = _cdpPriceOracle().getAssetPriceWithTimestamp(asset);
            require(price > 0, "invalid price");
            _requireFreshPrice(timestamp);
            CollateralConfig memory config = collateralConfigs[asset];
            uint requiredCollateralValue = (debt * config.minCR) / WAD;
            uint requiredCollateral = (requiredCollateralValue * config.unitScale) / price;
            // Enforce a 1 wei buffer when debt exists to protect against rounding
            if (vault.collateral <= requiredCollateral + 1) {
                maxAmount = 0; // exactly at buffer or below => nothing withdrawable
            } else {
                maxAmount = vault.collateral - requiredCollateral - 1;
            }
        }
        if (maxAmount > 0) {
            // Update vault balance then move funds from custody
            vault.collateral -= maxAmount;
            _cdpVault().withdraw(msg.sender, asset, maxAmount);
            emit Withdrawn(msg.sender, asset, maxAmount);
            emit VaultUpdated(msg.sender, asset, vault.collateral, vault.scaledDebt);
        }
    }

    /**
     * @notice Mint a specific amount of USDST against collateral
     * @dev Checks debtCeiling and debtFloor, accrues first, and updates scaled debt and books
     *      Enforces CR ≥ minCR after mint
     */
    function mint(address asset, uint amountUSD) external whenNotPaused(asset) onlyActiveAsset(asset) {
        _requireUsdstOperational();
        // Accrue fees so debt math uses the latest rateAccumulator
        _accrue(asset);
        require(amountUSD > 0, "CDPEngine: zero amount");
        // Load config/state and caller's vault
        CollateralConfig memory assetConfig = collateralConfigs[asset];
        CollateralGlobalState storage assetState = collateralGlobalStates[asset];
        Vault storage userVault = vaults[msg.sender][asset];
        // Compute current debt in USD using scaledDebt and rateAccumulator
        uint currentDebt = (userVault.scaledDebt * assetState.rateAccumulator) / RAY;
        // Value collateral in USD and compute borrow headroom from minCR
        (uint price, uint timestamp) = _cdpPriceOracle().getAssetPriceWithTimestamp(asset);
        require(price > 0, "invalid price");
        _requireFreshPrice(timestamp);
        uint collateralValueUSD_calc = (userVault.collateral * price) / assetConfig.unitScale;
        uint maxBorrowableUSD = (collateralValueUSD_calc * WAD) / assetConfig.minCR;
        require(currentDebt + amountUSD < maxBorrowableUSD, "CDPEngine: insufficient collateral");
        // Enforce per-asset debt ceiling vs current outstanding debt plus unbacked bad debt
        if (assetConfig.debtCeiling > 0) {
            uint assetDebtUSD = (assetState.totalScaledDebt * assetState.rateAccumulator) / RAY;
            require(assetDebtUSD + badDebtUSDST[asset] + amountUSD <= assetConfig.debtCeiling, "CDPEngine: debt ceiling exceeded");
        }
        // Increase scaled debt (principal) using current index
        uint scaledAdd = (amountUSD * RAY + assetState.rateAccumulator - 1) / assetState.rateAccumulator;
        userVault.scaledDebt += scaledAdd;
        assetState.totalScaledDebt += scaledAdd;
        // Enforce per-vault debt floor post-mint
        uint totalDebtAfter = (userVault.scaledDebt * assetState.rateAccumulator) / RAY;
        if (assetConfig.debtFloor > 0) {
            require(totalDebtAfter >= assetConfig.debtFloor, "CDPEngine: below debt floor");
        }
        // Mint USDST to the user; fees are realized in _accrue
        _mintUSDST(msg.sender, amountUSD);
        emit USDSTMinted(msg.sender, asset, amountUSD, assetState.totalScaledDebt, assetState.rateAccumulator);
        emit VaultUpdated(msg.sender, asset, userVault.collateral, userVault.scaledDebt);
    }

    /**
     * @notice Mint the maximum safe USDST amount (applies 1-wei buffer)
     * @dev Computes headroom from CR and minCR, enforces ceiling/floor, and mints to user
     */
    function mintMax(address asset) external whenNotPaused(asset) onlyActiveAsset(asset) returns (uint amountMinted) {
        _requireUsdstOperational();
        // Accrue to make the index current
        _accrue(asset);
        CollateralConfig memory config = collateralConfigs[asset];
        CollateralGlobalState storage assetState = collateralGlobalStates[asset];
        Vault storage userVault = vaults[msg.sender][asset];
        // Current owed in USD
        uint currentDebt = (userVault.scaledDebt * assetState.rateAccumulator) / RAY;
        // Compute borrow headroom from collateral value and minCR
        (uint price, uint timestamp) = _cdpPriceOracle().getAssetPriceWithTimestamp(asset);
        require(price > 0, "invalid price");
        _requireFreshPrice(timestamp);
        uint collateralValueUSD_calc = (userVault.collateral * price) / config.unitScale;
        uint maxBorrowableUSD = (collateralValueUSD_calc * WAD) / config.minCR;
        require(maxBorrowableUSD > currentDebt, "No borrowing power");
        uint available = maxBorrowableUSD - currentDebt;
        // Apply 1 wei buffer to avoid rounding into liquidation edge
        amountMinted = available > 1 ? (available - 1) : 0; // 1-wei safety buffer
        require(amountMinted > 0, "No borrowing power");
        // Enforce per-asset ceiling vs current outstanding debt plus unbacked bad debt
        if (config.debtCeiling > 0) {
            uint assetDebtUSD = (assetState.totalScaledDebt * assetState.rateAccumulator) / RAY;
            require(assetDebtUSD + badDebtUSDST[asset] + amountMinted <= config.debtCeiling, "CDPEngine: debt ceiling exceeded");
        }
        // Increase scaled principal at current index
        uint scaledAdd = (amountMinted * RAY + assetState.rateAccumulator - 1) / assetState.rateAccumulator;
        userVault.scaledDebt += scaledAdd;
        assetState.totalScaledDebt += scaledAdd;
        // Enforce per-vault floor after mint
        uint totalDebtAfter = (userVault.scaledDebt * assetState.rateAccumulator) / RAY;
        if (config.debtFloor > 0) {
            require(totalDebtAfter >= config.debtFloor, "CDPEngine: below debt floor");
        }
        // Mint funds to the user
        _mintUSDST(msg.sender, amountMinted);
        emit USDSTMinted(msg.sender, asset, amountMinted, assetState.totalScaledDebt, assetState.rateAccumulator);
        emit VaultUpdated(msg.sender, asset, userVault.collateral, userVault.scaledDebt);
    }

    function repay(address asset, uint amountUSD) external onlyKnownAsset(asset) {
        _accrue(asset);
        require(amountUSD > 0, "CDPEngine: zero amount");

        CollateralConfig memory config = collateralConfigs[asset];
        CollateralGlobalState storage assetState = collateralGlobalStates[asset];
        Vault storage userVault = vaults[msg.sender][asset];

        uint owed = (userVault.scaledDebt * assetState.rateAccumulator) / RAY;
        require(owed > 0, "CDPEngine: no debt");

        // Convert request to normalized delta
        uint repayAmount = amountUSD > owed ? owed : amountUSD;
        uint scaledDelta = (repayAmount * RAY) / assetState.rateAccumulator;
        if (scaledDelta > userVault.scaledDebt) scaledDelta = userVault.scaledDebt;

        // Preview post-repay debt for floor check
        uint newScaledDebt = userVault.scaledDebt - scaledDelta;
        uint owedAfterPreview = (newScaledDebt * assetState.rateAccumulator) / RAY;
        if (owedAfterPreview > 1 && config.debtFloor > 0 && owedAfterPreview < config.debtFloor) {
            revert("CDPEngine: repay leaves debt below floor; use repayAll");
        }

        // Exact extinguished USD at current index
        uint owedForDelta = (scaledDelta * assetState.rateAccumulator) / RAY;

        _burnUSDST(msg.sender, owedForDelta);

        userVault.scaledDebt = newScaledDebt;
        assetState.totalScaledDebt -= scaledDelta;

        // Dust cleanup (≤ 1 wei of USD debt)
        if (owedAfterPreview <= 1) {
            if (userVault.scaledDebt > 0) {
                assetState.totalScaledDebt -= userVault.scaledDebt;
                userVault.scaledDebt = 0;
            }
        }

        emit USDSTBurned(msg.sender, asset, owedForDelta, assetState.totalScaledDebt, assetState.rateAccumulator);
        emit VaultUpdated(msg.sender, asset, userVault.collateral, userVault.scaledDebt);
    }

    /**
     * @notice Repay all USDST debt and clear rounding by setting scaledDebt to zero
     * @dev Burns full owed (principal + fee), mints fee to collector, and zeroes principal book
     */
    function repayAll(address asset) external onlyKnownAsset(asset) {
        // Accrue to settle fees and compute exact owed at current index
        _accrue(asset);
        CollateralGlobalState storage assetState = collateralGlobalStates[asset];
        Vault storage userVault = vaults[msg.sender][asset];
        require(userVault.scaledDebt > 0, "CDPEngine: no debt");
        // Total owed in USD includes both principal and stability fee
        uint owed = (userVault.scaledDebt * assetState.rateAccumulator) / RAY;
        uint scaledDebtToRemove = userVault.scaledDebt;
        // Burn user's USDST equal to owed
        _burnUSDST(msg.sender, owed);
        userVault.scaledDebt = 0;
        assetState.totalScaledDebt -= scaledDebtToRemove;

        emit USDSTBurned(msg.sender, asset, owed, assetState.totalScaledDebt, assetState.rateAccumulator);
        emit VaultUpdated(msg.sender, asset, userVault.collateral, userVault.scaledDebt);
    }

    /**
    * @notice Liquidate an undercollateralized vault for a given collateral asset
    * @dev Steps:
    *      - Accrue, assert unhealthy (CR < LR)
    *      - Cap repay by totalDebt, closeFactor, and coverage INCLUDING penalty
    *      - Burn EXACT debt extinguished (handles rounding)
    *      - Mint fee to FeeCollector; reduce scaled principal/books
    *      - Seize collateral equal to (repay + penalty) at oracle price
    *      - Emit events and dust-clean if remainder <= 1 wei
    * @param collateralAsset Address of the collateral token
    * @param borrower Address of the vault owner being liquidated
    * @param debtToCover Desired repay amount in wei (18 decimals)
    */
    function liquidate(
        address collateralAsset,
        address borrower,
        uint debtToCover
    ) external onlyKnownAsset(collateralAsset) whenNotPaused(collateralAsset) {
        _requireUsdstOperational();
        require(borrower != address(0) && borrower != msg.sender, "CDPEngine: invalid borrower");
        require(debtToCover > 0, "CDPEngine: zero debt amount");

        _accrue(collateralAsset);

        CollateralConfig memory config = collateralConfigs[collateralAsset];
        CollateralGlobalState storage assetState = collateralGlobalStates[collateralAsset];
        Vault storage borrowerVault = vaults[borrower][collateralAsset];
        require(borrowerVault.scaledDebt > 0, "CDPEngine: no debt to liquidate");

        uint borrowerCR = collateralizationRatio(borrower, collateralAsset);
        require(borrowerCR < config.liquidationRatio, "CDPEngine: position healthy");

        // Prices & caps
        (uint priceCollWei, uint timestamp) = _cdpPriceOracle().getAssetPriceWithTimestamp(collateralAsset);
        require(priceCollWei > 0, "CDPEngine: invalid collateral price");

        uint totalDebtWei   = (borrowerVault.scaledDebt * assetState.rateAccumulator) / RAY;
        uint closeFactorCap = (totalDebtWei * config.closeFactorBps) / 10000;

        uint collateralWei = (borrowerVault.collateral * priceCollWei) / config.unitScale;
        // Ensure repay + penalty can be paid fully in collateral:
        // repay <= collateralWei * 10000 / (10000 + penaltyBps)
        uint coverageCap = (collateralWei * 10000) / (10000 + config.liquidationPenaltyBps);

        // Underwater vaults, and vaults the close factor would leave below the floor, liquidate in full
        bool underwater = coverageCap < totalDebtWei;
        if (underwater || totalDebtWei <= config.debtFloor || totalDebtWei - closeFactorCap < config.debtFloor) {
            closeFactorCap = totalDebtWei;
        }

        // Repay amount capped by all constraints
        uint repay = debtToCover;
        if (repay > closeFactorCap) repay = closeFactorCap;
        if (repay > coverageCap)    repay = coverageCap;

        uint scaledDebtToLiquidate = repay == totalDebtWei
            ? borrowerVault.scaledDebt
            : (repay * RAY) / assetState.rateAccumulator;
        uint owedForDelta = (scaledDebtToLiquidate * assetState.rateAccumulator) / RAY;

        uint penaltyWei = (owedForDelta * config.liquidationPenaltyBps) / 10000;
        uint collateralToSeize = ((owedForDelta + penaltyWei) * config.unitScale) / priceCollWei;
        if (collateralToSeize > borrowerVault.collateral) collateralToSeize = borrowerVault.collateral;
        require(scaledDebtToLiquidate > 0 && owedForDelta > 0 && collateralToSeize > 0, "CDPEngine: liquidation too small");

        // Burn exact extinguished debt
        _burnUSDST(msg.sender, owedForDelta);

        borrowerVault.scaledDebt   -= scaledDebtToLiquidate;
        assetState.totalScaledDebt -= scaledDebtToLiquidate;

        borrowerVault.collateral -= collateralToSeize;
        _cdpVault().seize(borrower, collateralAsset, msg.sender, collateralToSeize);

        uint finalDebtWei = (borrowerVault.scaledDebt * assetState.rateAccumulator) / RAY;

        if (borrowerVault.scaledDebt > 0) {
            if (repay == coverageCap) {
                // Collateral exhausted: write the rest off, leftover dust collateral goes to the protocol
                assetState.totalScaledDebt -= borrowerVault.scaledDebt;
                borrowerVault.scaledDebt = 0;
                badDebtUSDST[collateralAsset] += finalDebtWei;
                emit BadDebtRealized(collateralAsset, borrower, finalDebtWei);

                uint dustCollateral = borrowerVault.collateral;
                if (dustCollateral > 0) {
                    borrowerVault.collateral = 0;
                    _cdpVault().seize(borrower, collateralAsset, address(_feeCollector()), dustCollateral);
                }
            } else {
                uint remainingCoverage = ((borrowerVault.collateral * priceCollWei) / config.unitScale * 10000)
                    / (10000 + config.liquidationPenaltyBps);
                require(
                    finalDebtWei >= config.debtFloor && (!underwater || remainingCoverage >= config.debtFloor),
                    "CDPEngine: liquidation leaves dust"
                );
            }
        }

        emit LiquidationExecuted(
            borrower,
            collateralAsset,
            owedForDelta,
            penaltyWei,
            collateralToSeize,
            msg.sender,
            finalDebtWei,
            assetState.rateAccumulator
        );

        emit VaultUpdated(borrower, collateralAsset, borrowerVault.collateral, borrowerVault.scaledDebt);
    }

    // ───────────────────────── Accrual & Views ──────────────────────────────
    /**
     * @notice Accrue stability fees for an asset by advancing the rateAccumulator
     * @dev Uses discrete compounding: newRate = oldRate * rpow(stabilityFeeRate, dt, RAY) / RAY
     * @dev Routes fees from exact index growth
     */
    function _accrue(address asset) internal {
        // Load config/state for the collateral asset
        CollateralConfig memory assetConfig = collateralConfigs[asset];
        CollateralGlobalState storage assetState = collateralGlobalStates[asset];
        if (assetState.lastAccrual == 0) {
            assetState.lastAccrual = block.timestamp;
            assetState.rateAccumulator = RAY;
            return;
        }
        uint dt = block.timestamp - assetState.lastAccrual; if (dt == 0) return;
        uint oldRate = assetState.rateAccumulator;
        // Compute per-period factor via fixed-point exponentiation (RAY scale)
        uint factor = _rpow(assetConfig.stabilityFeeRate, dt, RAY);
        // Advance accumulator, ensuring monotonicity (never below RAY)
        uint newRate = (oldRate * factor) / RAY; if (newRate < RAY) { newRate = RAY; }
        // Route fees from exact index growth:
        if (assetState.totalScaledDebt > 0 && newRate > oldRate) {
            uint feeUSD = (assetState.totalScaledDebt * (newRate - oldRate)) / RAY;
            _routeFees(asset, feeUSD);
        }
        // Persist state and emit observability event
        assetState.rateAccumulator = newRate; assetState.lastAccrual = block.timestamp;
        emit Accrued(asset, oldRate, assetState.rateAccumulator, dt, assetState.totalScaledDebt);
    }

    /**
     * @notice Configure per-asset risk parameters
     * @dev Validates bounds for LR, minCR, penalty, close-factor, rate, floor/ceiling.
     *      unitScale is deliberately NOT a parameter. It is the divisor in every collateral
     *      valuation, so rewriting it on an open book rescales every CR for the asset in one
     *      block (1e18 -> 1e19 makes a CR-3 vault liquidatable at 0.3; 1e18 -> 1e17 lets
     *      borrowers mint 10x unbacked). On first listing it is derived from the token's own
     *      decimals() and the asset must be a TokenFactory token; later calls leave it untouched.
     *      resyncUnitScale is the only re-derivation path and requires pause + zero debt.
     */
    function setCollateralAssetParams(
        address asset,
        uint liquidationRatio,
        uint minCR,
        uint liquidationPenaltyBps,
        uint closeFactorBps,
        uint stabilityFeeRate,
        uint debtFloor,
        uint debtCeiling,
        bool pause
    ) public onlyOwner {
        require(asset != address(0), "CDPEngine: invalid asset");
        require(liquidationRatio >= WAD, "CDPEngine: LR too low");
        require(minCR >= liquidationRatio, "CDPEngine: minCR < LR");
        require(liquidationPenaltyBps >= 500 && liquidationPenaltyBps <= 3000, "penalty out of range");
        require(closeFactorBps >= 5000 && closeFactorBps <= 10000, "CDPEngine: close factor out of range");
        require(stabilityFeeRate >= RAY, "CDPEngine: stability fee too low");
        if (debtCeiling > 0) { require(debtFloor <= debtCeiling, "CDPEngine: debt floor above ceiling"); }

        // Must run before the rate is overwritten, so elapsed time accrues at the old rate.
        if (collateralGlobalStates[asset].lastAccrual != 0) { _accrue(asset); }

        CollateralConfig storage config = collateralConfigs[asset];
        if (config.unitScale == 0) {
            // First listing: membership and scale come from the token itself, not from calldata.
            require(_tokenFactory().isFactoryToken(asset), "CDPEngine: not a factory token");
            config.unitScale = _deriveUnitScale(asset);
        }
        config.liquidationRatio = liquidationRatio;
        config.minCR = minCR;
        config.liquidationPenaltyBps = liquidationPenaltyBps;
        config.closeFactorBps = closeFactorBps;
        config.stabilityFeeRate = stabilityFeeRate;
        config.debtFloor = debtFloor;
        config.debtCeiling = debtCeiling;
        config.isPaused = pause;

        if (!isSupportedAsset[asset]) { isSupportedAsset[asset] = true; }
        _enumerateAsset(asset);

        emit CollateralConfigured(
            asset,
            liquidationRatio,
            minCR,
            liquidationPenaltyBps,
            closeFactorBps,
            stabilityFeeRate,
            debtFloor,
            debtCeiling,
            config.unitScale,
            pause
        );
    }

    /**
     * @dev 10**decimals() for a listed token. Read through IERC20Metadata so SolidVM dispatches
     *      to the token's own override (see PoolFactory._rateMultiplierFor for why not ERC20(t)).
     */
    function _deriveUnitScale(address asset) internal view returns (uint) {
        uint dec = uint(IERC20Metadata(asset).decimals());
        require(dec <= 36, "CDPEngine: unsupported token decimals");
        return 10 ** dec;
    }

    /**
     * @notice Re-derive an asset's unitScale from its token decimals().
     * @dev Owner-only escape hatch for a listing whose stored unitScale is wrong (e.g. a legacy
     *      admin-typed value). Allowed only while the asset is paused AND has zero outstanding
     *      debt: pause closes the deposit -> resync -> mint race inside one block, and zero debt
     *      means no vault's CR can move. Emits before writing so the old value is the real old value.
     */
    function resyncUnitScale(address asset) external onlyOwner {
        require(collateralConfigs[asset].unitScale > 0, "CDPEngine: asset not configured");
        require(collateralConfigs[asset].isPaused, "CDPEngine: pause asset first");
        require(collateralGlobalStates[asset].totalScaledDebt == 0, "CDPEngine: debt outstanding");
        require(_tokenFactory().isFactoryToken(asset), "CDPEngine: not a factory token");
        uint newUnitScale = _deriveUnitScale(asset);
        emit UnitScaleResynced(asset, collateralConfigs[asset].unitScale, newUnitScale);
        collateralConfigs[asset].unitScale = newUnitScale;
    }

    /**
     * @notice Batch configure multiple collateral assets in one transaction
     * @dev All arrays must have equal non-zero length N; i-th entries map to the same asset.
     *      No unitScales array: unitScale is derived per asset in setCollateralAssetParams.
     */
    function setCollateralAssetParamsBatch(
        address[] calldata assets,
        uint[] calldata liquidationRatios,
        uint[] calldata minCRs,
        uint[] calldata liquidationPenaltyBpsArr,
        uint[] calldata closeFactorBpsArr,
        uint[] calldata stabilityFeeRates,
        uint[] calldata debtFloors,
        uint[] calldata debtCeilings,
        bool[] calldata pauses
    ) external onlyOwner {
        uint len = assets.length;
        require(len > 0, "CDPEngine: empty batch");
        require(
            liquidationRatios.length == len &&
            minCRs.length == len &&
            liquidationPenaltyBpsArr.length == len &&
            closeFactorBpsArr.length == len &&
            stabilityFeeRates.length == len &&
            debtFloors.length == len &&
            debtCeilings.length == len &&
            pauses.length == len,
            "CDPEngine: array length mismatch"
        );
        for (uint i = 0; i < len; i++) {
            setCollateralAssetParams(
                assets[i],
                liquidationRatios[i],
                minCRs[i],
                liquidationPenaltyBpsArr[i],
                closeFactorBpsArr[i],
                stabilityFeeRates[i],
                debtFloors[i],
                debtCeilings[i],
                pauses[i]
            );
        }
    }

    /** Owner-only: pause/unpause a specific asset */
    function setPaused(address asset, bool isPaused) external onlyOwner {
        require(isSupportedAsset[asset], "CDPEngine: unsupported asset");
        collateralConfigs[asset].isPaused = isPaused;
        emit Paused(asset, isPaused);
    }

    /** Owner-only: pause/unpause the entire CDP engine */
    function setPausedGlobal(bool isPaused) external onlyOwner {
        globalPaused = isPaused;
        emit PausedGlobal(isPaused);
    }

    /** Owner-only: toggle support for a collateral asset (pseudo-remove/add) */
    /// @param asset The asset to toggle support for.
    /// @param supported Whether the asset should be supported.
    /// @dev WARNING: This function can result in financial loss if there are open positions for the asset.
    ///      Enabling requires an existing config so the zero-unitScale state is unreachable.
    function setSupportedAsset(address asset, bool supported) external onlyOwner {
        require(asset != address(0), "CDPEngine: invalid asset");
        if (supported) {
            require(collateralConfigs[asset].unitScale > 0, "CDPEngine: asset not configured");
        }
        isSupportedAsset[asset] = supported;
    }

    /**
     * @dev Fixed-point exponentiation (Maker-style), rounding half up.
     * @param x Base in RAY
     * @param n Exponent (uint)
     * @param base Radix (RAY = 1e27)
     * @return z Result in RAY
     */
    function _rpow(uint x, uint n, uint base) internal pure returns (uint z) {
        if (x == 0) return n == 0 ? base : 0;
        z = (n % 2 == 0) ? base : x;
        uint half = base / 2;
        for (n /= 2; n > 0; n /= 2) {
            uint xx = x * x;
            x = (xx + half) / base; // round
            if (n % 2 == 1) {
                uint zx = z * x;
                z = (zx + half) / base; // round
            }
        }
        return z;
    }

    /**
    * @notice Compute the user's collateralization ratio for a given asset (WAD scale; 1e18 = 1.0).
    * @dev CR = collateralUSD / debtUSD
    *      collateralUSD = (vault.collateral * price) / unitScale
    *      debtUSD      = (vault.scaledDebt * rateAccumulator) / RAY
    *      Returns type(uint).max when debt is zero (interpreted as infinite CR).
    * @param user  Vault owner address.
    * @param asset Collateral asset address.
    * @return crWad Collateralization ratio in WAD units.
    */



    function collateralizationRatio(address user, address asset) public view returns (uint crWad) {
        CollateralGlobalState storage s = collateralGlobalStates[asset];
        Vault storage v = vaults[user][asset];
        uint debtUSD = (v.scaledDebt * s.rateAccumulator) / RAY;
        if (debtUSD == 0) return (2**256 - 1);
        (uint price, uint timestamp) = _cdpPriceOracle().getAssetPriceWithTimestamp(asset);
        require(price > 0, "invalid price");
        _requireFreshPrice(timestamp);
        uint unitScale = collateralConfigs[asset].unitScale;
        require(unitScale > 0, "CDPEngine: asset not configured");
        uint collateralUSD = (v.collateral * price) / unitScale;
        return (collateralUSD * WAD) / debtUSD;
    }





    // ═══════════════════════════════════════════════════════════════════════════════════════════════════
    // ════════════════════════════════════════════ BAD DEBT ═════════════════════════════════════════════
    // ═══════════════════════════════════════════════════════════════════════════════════════════════════





    // ─────────────── Bad Debt State ───────────────

    mapping(address => uint) public record badDebtUSDST; // 1e18, bad debt (per-asset), non-accruing


    // ─────────────── Bad Debt Events ───────────────

    event BadDebtRealized(address indexed asset, address indexed borrower, uint amountUSDST);
    event BadDebtRepaid(address indexed asset, uint amountUSDST, uint badDebtRemaining);


    // ─────────────── Bad Debt Functions ───────────────

    /// @notice Burns the caller's USDST against an asset's bad debt, clamped to what remains. Nothing is paid back.
    function coverBadDebt(address asset, uint256 amountUSDST) external onlyKnownAsset(asset) {
        uint256 bad = badDebtUSDST[asset];
        uint256 burned = amountUSDST < bad ? amountUSDST : bad;
        require(burned > 0, "CDPEngine: nothing to cover");
        _burnUSDST(msg.sender, burned);
        badDebtUSDST[asset] = bad - burned;
        emit BadDebtRepaid(asset, burned, badDebtUSDST[asset]);
    }




    // ═══════════════════════════════════════════════════════════════════════════════════════════════════
    // ═══════════════════════ COLLATERAL ENUMERATION & AGGREGATE DEBT VIEWS ══════════════════════════════
    // ═══════════════════════════════════════════════════════════════════════════════════════════════════
    // Read-only surface for off-chain consumers (DefiLlama TVL/borrows adapters, dashboards).

    address[] public record collateralAssets;  // every asset ever configured (never removed)

    event CollateralAssetEnumerated(address indexed asset, uint256 index);

    function _isEnumerated(address asset) internal view returns (bool) {
        uint len = collateralAssets.length;
        for (uint i = 0; i < len; i++) {
            if (collateralAssets[i] == asset) return true;
        }
        return false;
    }

    function _enumerateAsset(address asset) internal {
        if (!_isEnumerated(asset)) {
            collateralAssets.push(asset);
            emit CollateralAssetEnumerated(asset, collateralAssets.length - 1);
        }
    }

    /// @notice One-time backfill of collateralAssets for assets configured before this upgrade.
    /// @dev Accepts only assets that already have a config (unitScale is derived > 0 at first listing),
    ///      so a typo'd address cannot enter the enumeration. Duplicates are skipped, not reverted.
    function registerCollateralAssets(address[] calldata assets) external onlyOwner {
        for (uint i = 0; i < assets.length; i++) {
            require(collateralConfigs[assets[i]].unitScale > 0, "CDPEngine: not configured");
            _enumerateAsset(assets[i]);
        }
    }

    /// @notice Live USDST debt for one collateral asset, WAD (1e18).
    /// @dev Uses the stored rateAccumulator — no accrual side effects, so safe from eth_call.
    ///      Slightly understates true debt between accruals.
    function totalDebt(address asset) public view returns (uint256) {
        CollateralGlobalState storage s = collateralGlobalStates[asset];
        uint rate = s.rateAccumulator;
        if (rate == 0) rate = RAY; // configured but never accrued: index defaults to 1.0
        return (s.totalScaledDebt * rate) / RAY;
    }

    /// @notice Sum of totalDebt over every enumerated collateral asset, WAD (1e18).
    /// @dev Includes assets whose support was later toggled off — their debt is still outstanding.
    function totalDebtAll() external view returns (uint256 total) {
        uint len = collateralAssets.length;
        for (uint i = 0; i < len; i++) {
            total += totalDebt(collateralAssets[i]);
        }
        return total;
    }

    /// @notice Number of enumerated collateral assets.
    function collateralAssetCount() external view returns (uint256) {
        return collateralAssets.length;
    }

    /// @notice Enumerated collateral asset at index i.
    function collateralAssetAt(uint256 i) external view returns (address) {
        require(i < collateralAssets.length, "CDPEngine: index out of range");
        return collateralAssets[i];
    }

    /// @notice Per-asset risk params for off-chain borrow-market adapters.
    /// @return paused true when the asset itself OR the whole engine is paused
    function collateralParams(address asset) external view returns (
        uint256 liquidationRatio,
        uint256 minCR,
        uint256 stabilityFeeRate,
        uint256 debtFloor,
        uint256 debtCeiling,
        bool paused
    ) {
        CollateralConfig storage c = collateralConfigs[asset];
        return (
            c.liquidationRatio,
            c.minCR,
            c.stabilityFeeRate,
            c.debtFloor,
            c.debtCeiling,
            c.isPaused || globalPaused
        );
    }

}