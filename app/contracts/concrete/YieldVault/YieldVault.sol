import "../../abstract/ERC4626/ERC4626.sol";
import "../../abstract/ERC20/IERC20.sol";
import "../../abstract/ERC20/access/Ownable.sol";
import "../../abstract/ERC20/utils/Pausable.sol";
import "../Lending/PriceOracle.sol";

/// @title YieldVault
/// @notice ERC-4626 vault with:
///         - idle/deployed capital accounting
///         - instant withdraw/redeem when enough unreserved idle exists
///         - FIFO async redemption queue otherwise
///         - process-then-claim flow for robustness
///         - checkpointed, distributor-funded savings-rate accrual
///
/// Design goals for this version:
/// - ship a simple, defensible queue quickly
/// - avoid pro-rata settlement math
/// - avoid claim-time live queue pricing
/// - reserve processed claims so they cannot be redeployed or re-used
/// - preserve NAV accounting while preventing donations from earning retroactive accrual
contract record YieldVault is ERC4626, Ownable, Pausable {
    uint256 public constant MAX_PER_SECOND_SAVINGS_RATE = 1000000021979553151239153027;
    uint256 public constant MINIMUM_LIQUIDITY = 1000;
    address public constant DEAD_SHARES_ADDRESS = address(0x000000000000000000000000000000000000dEaD);

    struct WithdrawalRequest {
        uint256 shares;
        address receiver;
        uint64 next;
        bool exists;
    }

    uint256 public deployedAssets;
    uint256 public minIdleBps;
    bool public vaultInitialized;

    bool private locked;

    mapping(address => bool) public approvedStrategies;
    mapping(address => uint256) public strategyDebt;

    uint64 public nextRequestId = 1;
    uint64 public queueHead;
    uint64 public queueTail;
    uint256 public totalQueuedShares;

    mapping(uint64 => address) public requestOwner;
    mapping(uint64 => WithdrawalRequest) public requests;
    mapping(address => uint64) public activeRequestId;

    mapping(address => uint256) public claimableAssets;
    uint256 public totalClaimableAssets;

    uint256 public perSecondSavingsRate;
    uint256 public lastAccrual;
    address public rewardDistributor;
    bool public accrualInitialized;
    uint256 public accrualBaseAssets;

    // --- Permissionless protocol-fee sweep (appended; do not reorder above) ---
    address public feeCollector;                            // 0 => DEFAULT_FEE_COLLECTOR (0x100d)
    address public priceOracle;                             // 0 => DEFAULT_PRICE_ORACLE (0x1002)
    uint256 public sweepBuffer;                             // asset (wad) retained above principal
    mapping(address => address) public strategyYieldToken; // strategy => yield token
    uint256 public priceMaxAge;

    event VaultInitialized(address indexed asset, string name, string symbol);
    event AccrualInitialized(uint256 perSecondSavingsRate, uint256 lastAccrual);
    event Accrued(address indexed distributor, uint256 targetAmount, uint256 creditedAmount);
    event PerSecondSavingsRateUpdated(uint256 oldRate, uint256 newRate);
    event RewardDistributorUpdated(address indexed oldDistributor, address indexed newDistributor);
    event StrategyApprovalUpdated(address indexed strategy, bool approved);
    event MinIdleBpsUpdated(uint256 minIdleBps);
    event CapitalDeployed(address indexed strategy, uint256 assets, uint256 strategyDebt, uint256 totalDeployed);
    event CapitalReturned(
        address indexed strategy,
        uint256 assetsReturned,
        uint256 principalRepaid,
        uint256 realizedProfit,
        uint256 strategyDebt,
        uint256 totalDeployed
    );
    event StrategyLossReported(address indexed strategy, uint256 loss, uint256 strategyDebt, uint256 totalDeployed);
    event WithdrawalRequested(uint64 indexed requestId, address indexed owner, address indexed receiver, uint256 shares);
    event WithdrawalCanceled(uint64 indexed requestId, address indexed owner, uint256 shares);
    event WithdrawalPaidImmediately(address indexed owner, address indexed receiver, uint256 sharesBurned, uint256 assetsPaid);
    event QueueProcessed(
        uint64 indexed requestId,
        address indexed owner,
        uint256 sharesBurned,
        uint256 assetsReserved,
        bool fullyProcessed
    );
    event WithdrawalClaimed(address indexed owner, address indexed receiver, uint256 assets);
    event FeeCollectorUpdated(address indexed oldFeeCollector, address indexed newFeeCollector);
    event PriceOracleUpdated(address indexed oldOracle, address indexed newOracle);
    event SweepBufferUpdated(uint256 oldBuffer, uint256 newBuffer);
    event StrategyYieldTokenUpdated(address indexed strategy, address indexed yieldToken);
    event StrategySurplusSwept(
        address indexed strategy,
        address indexed yieldToken,
        address indexed feeCollector,
        uint256 amount,
        uint256 holdings,
        uint256 rate
    );
    event PriceMaxAgeSet(uint256 oldMaxAge, uint256 newMaxAge);

    constructor(address initialOwner)
        Ownable(initialOwner)
        ERC4626(address(0))
    {}

    modifier nonReentrant() {
        require(!locked, "YieldVault: reentrant call");
        locked = true;
        _;
        locked = false;
    }

    function initialize(
        address asset_,
        string name_,
        string symbol_
    ) external onlyOwner {
        require(!vaultInitialized, "YieldVault: already initialized");
        require(asset_ != address(0), "YieldVault: asset=0");
        require(asset_ != address(this), "YieldVault: invalid asset");

        __ERC20_init(name_, symbol_);
        __ERC4626_init(asset_);
        vaultInitialized = true;
        minIdleBps = 0;
        nextRequestId = 1;

        emit VaultInitialized(asset_, name_, symbol_);
    }

    function initializeAccrual() external onlyOwner {
        _requireInitialized();
        _initializeAccrual();
    }

    // ---------------------------------------------------------------------
    // ERC-4626 accounting
    // ---------------------------------------------------------------------

    function totalAssets() public view override returns (uint256) {
        if (!vaultInitialized) return 0;
        return _economicAssets();
    }

    function activeAssets() public view returns (uint256) {
        uint256 gross = totalAssets();
        if (gross <= totalClaimableAssets) return 0;
        return gross - totalClaimableAssets;
    }

    /// @notice Queued-but-unprocessed shares stay in the ERC-4626 pricing base.
    ///         Only processed claimable assets are carved out as reserved liabilities.
    function activeSupply() public view returns (uint256) {
        return totalSupply();
    }

    function _convertToShares(uint256 assets, bool roundUp) internal view override returns (uint256) {
        uint256 supply = activeSupply();
        uint256 assetsBase = activeAssets();
        if (assets == 0) return 0;
        if (supply == 0) return assets;
        if (assetsBase == 0) return 0;
        return _mulDiv(assets, supply, assetsBase, roundUp);
    }

    function _convertToAssets(uint256 shares, bool roundUp) internal view override returns (uint256) {
        uint256 supply = activeSupply();
        uint256 assetsBase = activeAssets();
        if (shares == 0) return 0;
        if (supply == 0) return shares;
        if (assetsBase == 0) return 0;
        return _mulDiv(shares, assetsBase, supply, roundUp);
    }

    /// @dev The first deposit locks MINIMUM_LIQUIDITY shares at DEAD_SHARES_ADDRESS, so supply is
    ///      never small enough for a donated balance to round a later depositor's shares away.
    function previewDeposit(uint256 assets) public view override returns (uint256) {
        if (activeSupply() > 0) return _convertToShares(assets, false);
        return assets > MINIMUM_LIQUIDITY ? assets - MINIMUM_LIQUIDITY : 0;
    }

    function previewMint(uint256 shares) public view override returns (uint256) {
        if (activeSupply() > 0) return _convertToAssets(shares, true);
        return shares == 0 ? 0 : shares + MINIMUM_LIQUIDITY;
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        if (activeSupply() == 0) _mint(DEAD_SHARES_ADDRESS, MINIMUM_LIQUIDITY);
        super._deposit(caller, receiver, assets, shares);
    }

    function maxDeposit(address receiver) public view override returns (uint256) {
        if (!vaultInitialized || paused()) return 0;
        return super.maxDeposit(receiver);
    }

    function maxMint(address receiver) public view override returns (uint256) {
        if (!vaultInitialized || paused()) return 0;
        return super.maxMint(receiver);
    }

    function maxWithdraw(address owner_) public view override returns (uint256) {
        if (!vaultInitialized || paused()) return 0;
        uint256 ownerAssets = _convertToAssets(balanceOf(owner_), false);
        uint256 freeIdle = _freeIdleForInstantWithdrawals();
        return ownerAssets < freeIdle ? ownerAssets : freeIdle;
    }

    function maxRedeem(address owner_) public view override returns (uint256) {
        if (!vaultInitialized || paused()) return 0;
        uint256 ownerShares = balanceOf(owner_);
        uint256 idleShares = _convertToShares(_freeIdleForInstantWithdrawals(), false);
        return ownerShares < idleShares ? ownerShares : idleShares;
    }

    // ---------------------------------------------------------------------
    // Standard ERC-4626 flow (instant only)
    // ---------------------------------------------------------------------

    function deposit(uint256 assets, address receiver)
        public
        override
        whenNotPaused
        nonReentrant
        returns (uint256 shares)
    {
        _requireInitialized();
        require(assets > 0, "YieldVault: zero assets");
        address caller = _msgSender();
        _accrue();
        shares = previewDeposit(assets);
        require(shares > 0, "YieldVault: zero shares");
        _deposit(caller, receiver, assets, shares);
        _checkpointAccrualBase();
        return shares;
    }

    function mint(uint256 shares, address receiver)
        public
        override
        whenNotPaused
        nonReentrant
        returns (uint256 assets)
    {
        _requireInitialized();
        require(shares > 0, "YieldVault: zero shares");
        address caller = _msgSender();
        _accrue();
        assets = previewMint(shares);
        require(assets > 0, "YieldVault: zero assets");
        _deposit(caller, receiver, assets, shares);
        _checkpointAccrualBase();
        return assets;
    }

    function withdraw(uint256 assets, address receiver, address owner_)
        public
        override
        whenNotPaused
        nonReentrant
        returns (uint256 shares)
    {
        _requireInitialized();
        require(assets > 0, "YieldVault: zero assets");
        address caller = _msgSender();
        _accrue();
        require(assets <= maxWithdraw(owner_), "ERC4626: withdraw exceeds max");
        shares = previewWithdraw(assets);
        require(shares > 0, "YieldVault: zero shares");
        _withdraw(caller, receiver, owner_, assets, shares);
        _checkpointAccrualBase();
        return shares;
    }

    function redeem(uint256 shares, address receiver, address owner_)
        public
        override
        whenNotPaused
        nonReentrant
        returns (uint256 assets)
    {
        _requireInitialized();
        require(shares > 0, "YieldVault: zero shares");
        address caller = _msgSender();
        _accrue();
        require(shares <= maxRedeem(owner_), "ERC4626: redeem exceeds max");
        assets = previewRedeem(shares);
        require(assets > 0, "YieldVault: zero assets");
        _withdraw(caller, receiver, owner_, assets, shares);
        _checkpointAccrualBase();
        return assets;
    }

    // ---------------------------------------------------------------------
    // Async withdrawal flow
    // ---------------------------------------------------------------------

    function redeemOrQueue(uint256 shares, address receiver, address owner_)
        external
        whenNotPaused
        nonReentrant
        returns (uint256 paidNow, uint64 requestId)
    {
        _requireInitialized();
        require(owner_ != address(0), "YieldVault: owner=0");
        require(receiver != address(0), "YieldVault: receiver=0");
        require(shares > 0, "YieldVault: zero shares");

        address caller = _msgSender();
        _accrue();
        uint256 assets = previewRedeem(shares);
        require(assets > 0, "YieldVault: zero assets");

        if (_freeIdleForInstantWithdrawals() >= assets) {
            _withdraw(caller, receiver, owner_, assets, shares);
            _checkpointAccrualBase();
            emit WithdrawalPaidImmediately(owner_, receiver, shares, assets);
            return (assets, 0);
        }

        requestId = _requestRedeem(caller, shares, receiver, owner_);
        return (0, requestId);
    }

    function requestRedeem(uint256 shares, address receiver, address owner_)
        public
        whenNotPaused
        nonReentrant
        returns (uint64 requestId)
    {
        requestId = _requestRedeem(_msgSender(), shares, receiver, owner_);
        return requestId;
    }

    function cancelRequest() external nonReentrant {
        uint64 requestId = activeRequestId[_msgSender()];
        require(requestId != 0, "YieldVault: no active request");
        require(requestId == queueHead, "YieldVault: only head cancelable in v1");

        WithdrawalRequest storage r = requests[requestId];
        require(r.exists, "YieldVault: bad request");
        require(r.shares > 0, "YieldVault: already processed");

        uint256 shares = r.shares;
        uint64 next = r.next;

        totalQueuedShares -= shares;
        activeRequestId[_msgSender()] = 0;

        delete requests[requestId];
        delete requestOwner[requestId];
        if (next == 0) {
            delete queueHead;
            queueTail = 0;
        } else {
            queueHead = next;
        }

        _transfer(address(this), _msgSender(), shares);
        emit WithdrawalCanceled(requestId, _msgSender(), shares);
    }

    function processQueue(uint256 maxRequests, uint256 maxAssets)
        external
        onlyOwner
        whenNotPaused
        nonReentrant
        returns (uint256 processedRequests, uint256 burnedShares, uint256 reservedAssets)
    {
        _requireInitialized();
        require(maxRequests > 0, "YieldVault: zero maxRequests");
        _accrue();

        uint256 assetsRemaining = _freeIdleForQueueProcessing();
        if (maxAssets < assetsRemaining) {
            assetsRemaining = maxAssets;
        }

        uint64 current = queueHead;
        while (current != 0 && processedRequests < maxRequests && assetsRemaining > 0) {
            address owner_ = requestOwner[current];
            WithdrawalRequest storage r = requests[current];

            uint256 pendingShares = r.shares;
            if (pendingShares == 0) {
                current = _popProcessedHead(current, owner_);
                continue;
            }

            uint256 pendingAssets = previewRedeem(pendingShares);
            if (pendingAssets <= assetsRemaining) {
                r.shares = 0;
                totalQueuedShares -= pendingShares;
                burnedShares += pendingShares;
                reservedAssets += pendingAssets;
                claimableAssets[owner_] += pendingAssets;
                totalClaimableAssets += pendingAssets;
                assetsRemaining -= pendingAssets;

                _burn(address(this), pendingShares);
                emit QueueProcessed(current, owner_, pendingShares, pendingAssets, true);

                current = _popProcessedHead(current, owner_);
                processedRequests++;
            } else {
                uint256 sharesProcessable = previewWithdraw(assetsRemaining);
                if (sharesProcessable == 0) break;
                if (sharesProcessable > pendingShares) {
                    sharesProcessable = pendingShares;
                }

                uint256 assetsReservedNow = previewRedeem(sharesProcessable);
                if (assetsReservedNow == 0 || assetsReservedNow > assetsRemaining) break;

                r.shares = pendingShares - sharesProcessable;
                totalQueuedShares -= sharesProcessable;
                burnedShares += sharesProcessable;
                reservedAssets += assetsReservedNow;
                claimableAssets[owner_] += assetsReservedNow;
                totalClaimableAssets += assetsReservedNow;
                assetsRemaining -= assetsReservedNow;

                _burn(address(this), sharesProcessable);
                emit QueueProcessed(current, owner_, sharesProcessable, assetsReservedNow, false);
                processedRequests++;
                break;
            }
        }

        _checkpointAccrualBase();
        return (processedRequests, burnedShares, reservedAssets);
    }

    function claim(address receiver) external nonReentrant returns (uint256 assets) {
        _requireInitialized();
        require(receiver != address(0), "YieldVault: receiver=0");

        assets = claimableAssets[_msgSender()];
        require(assets > 0, "YieldVault: nothing claimable");

        claimableAssets[_msgSender()] = 0;
        totalClaimableAssets -= assets;
        require(IERC20(asset()).transfer(receiver, assets), "YieldVault: claim transfer failed");

        emit WithdrawalClaimed(_msgSender(), receiver, assets);
        return assets;
    }

    function _popProcessedHead(uint64 current, address owner_) internal returns (uint64 next) {
        WithdrawalRequest storage r = requests[current];
        next = r.next;
        activeRequestId[owner_] = 0;
        delete requestOwner[current];
        delete requests[current];
        if (next == 0) {
            delete queueHead;
            queueTail = 0;
        } else {
            queueHead = next;
        }
        return next;
    }

    function _requestRedeem(address caller, uint256 shares, address receiver, address owner_)
        internal
        returns (uint64 requestId)
    {
        _requireInitialized();
        require(owner_ != address(0), "YieldVault: owner=0");
        require(receiver != address(0), "YieldVault: receiver=0");
        require(shares > 0, "YieldVault: zero shares");
        require(balanceOf(owner_) >= shares, "YieldVault: insufficient shares");
        require(activeRequestId[owner_] == 0, "YieldVault: active request exists");

        if (caller != owner_) {
            _spendAllowance(owner_, caller, shares);
        }

        requestId = nextRequestId++;
        requestOwner[requestId] = owner_;
        requests[requestId] = WithdrawalRequest({
            shares: shares,
            receiver: receiver,
            next: 0,
            exists: true
        });

        activeRequestId[owner_] = requestId;
        totalQueuedShares += shares;
        _transfer(owner_, address(this), shares);

        if (queueTail == 0) {
            queueHead = requestId;
            queueTail = requestId;
        } else {
            requests[queueTail].next = requestId;
            queueTail = requestId;
        }

        emit WithdrawalRequested(requestId, owner_, receiver, shares);
        return requestId;
    }

    // ---------------------------------------------------------------------
    // Capital management
    // ---------------------------------------------------------------------

    function setStrategyApproval(address strategy, bool approved) external onlyOwner {
        _requireInitialized();
        require(strategy != address(0), "YieldVault: strategy=0");
        require(!approved || strategy != rewardDistributor, "YieldVault: strategy is distributor");
        approvedStrategies[strategy] = approved;
        emit StrategyApprovalUpdated(strategy, approved);
    }

    function setMinIdleBps(uint256 minIdleBps_) external onlyOwner {
        _requireInitialized();
        require(minIdleBps_ <= 10000, "YieldVault: idle bps too high");
        minIdleBps = minIdleBps_;
        emit MinIdleBpsUpdated(minIdleBps_);
    }

    function accrue() external onlyOwner whenNotPaused nonReentrant returns (uint256 credited) {
        _requireInitialized();
        credited = _accrue();
    }

    function setPerSecondSavingsRate(uint256 newRate)
        external
        onlyOwner
        whenNotPaused
        nonReentrant
        returns (uint256 credited)
    {
        _requireInitialized();
        _requireAccrualInitialized();
        require(newRate >= 1e27, "YieldVault: rate too low");
        require(newRate <= MAX_PER_SECOND_SAVINGS_RATE, "YieldVault: rate too high");
        credited = _accrue();

        uint256 oldRate = perSecondSavingsRate;
        perSecondSavingsRate = newRate;
        lastAccrual = block.timestamp;

        emit PerSecondSavingsRateUpdated(oldRate, newRate);
    }

    function setRewardDistributor(address newRewardDistributor)
        external
        onlyOwner
        whenNotPaused
        nonReentrant
        returns (uint256 credited)
    {
        _requireInitialized();
        _requireAccrualInitialized();
        require(newRewardDistributor != address(this), "YieldVault: distributor=vault");
        require(!approvedStrategies[newRewardDistributor], "YieldVault: distributor is strategy");
        require(strategyDebt[newRewardDistributor] == 0, "YieldVault: distributor has strategy debt");

        address oldRewardDistributor = rewardDistributor;
        credited = _accrue();
        rewardDistributor = newRewardDistributor;
        lastAccrual = block.timestamp;
        _checkpointAccrualBase();

        emit RewardDistributorUpdated(oldRewardDistributor, newRewardDistributor);
    }

    function deployCapital(address to, uint256 assets) external onlyOwner whenNotPaused nonReentrant {
        _requireInitialized();
        require(to != address(0), "YieldVault: to=0");
        require(approvedStrategies[to], "YieldVault: strategy not approved");
        require(assets > 0, "YieldVault: zero deploy");
        require(assets <= maxDeploy(), "YieldVault: deploy exceeds max");

        strategyDebt[to] += assets;
        deployedAssets += assets;
        require(IERC20(asset()).transfer(to, assets), "YieldVault: deploy failed");

        emit CapitalDeployed(to, assets, strategyDebt[to], deployedAssets);
    }

    function returnCapital(address from, uint256 assets) external onlyOwner nonReentrant {
        _requireInitialized();
        require(from != address(0), "YieldVault: from=0");
        require(assets > 0, "YieldVault: zero return");
        require(strategyDebt[from] > 0, "YieldVault: no strategy debt");
        bool isPaused = paused();
        if (!isPaused) {
            _accrue();
        }

        require(IERC20(asset()).transferFrom(from, address(this), assets), "YieldVault: return failed");

        uint256 principalRepaid = assets > strategyDebt[from] ? strategyDebt[from] : assets;
        uint256 realizedProfit = assets - principalRepaid;

        strategyDebt[from] -= principalRepaid;
        deployedAssets -= principalRepaid;
        if (!isPaused) {
            _checkpointAccrualBase();
        }

        emit CapitalReturned(from, assets, principalRepaid, realizedProfit, strategyDebt[from], deployedAssets);
    }

    /// @dev Callable while paused, so a loss is written down before exits reopen.
    function reportStrategyLoss(address strategy, uint256 loss) external onlyOwner nonReentrant {
        _requireInitialized();
        require(strategy != address(0), "YieldVault: strategy=0");
        require(loss > 0, "YieldVault: zero loss");
        require(loss <= strategyDebt[strategy], "YieldVault: loss exceeds debt");
        bool isPaused = paused();
        if (!isPaused) {
            _accrue();
        }

        strategyDebt[strategy] -= loss;
        deployedAssets -= loss;
        if (!isPaused) {
            _checkpointAccrualBase();
        } else if (accrualBaseAssets > activeAssets()) {
            // Paused: only lower the base, so the paused interval is not paid on lost assets.
            accrualBaseAssets = activeAssets();
        }
        emit StrategyLossReported(strategy, loss, strategyDebt[strategy], deployedAssets);
    }

    // ---------------------------------------------------------------------
    // Protocol-fee sweep (permissionless)
    // ---------------------------------------------------------------------

    function setFeeCollector(address newFeeCollector) external onlyOwner {
        _requireInitialized();
        require(newFeeCollector != address(this), "YieldVault: feeCollector=vault");
        address old = feeCollector;
        feeCollector = newFeeCollector;
        emit FeeCollectorUpdated(old, newFeeCollector);
    }

    function setPriceOracle(address newOracle) external onlyOwner {
        _requireInitialized();
        address old = priceOracle;
        priceOracle = newOracle;
        emit PriceOracleUpdated(old, newOracle);
    }

    function setPriceMaxAge(uint256 newMaxAge) external onlyOwner {
        _requireInitialized();
        uint256 old = priceMaxAge;
        priceMaxAge = newMaxAge;
        emit PriceMaxAgeSet(old, newMaxAge);
    }

    function setSweepBuffer(uint256 newBuffer) external onlyOwner {
        _requireInitialized();
        uint256 old = sweepBuffer;
        sweepBuffer = newBuffer;
        emit SweepBufferUpdated(old, newBuffer);
    }

    function setStrategyYieldToken(address strategy, address yieldToken) external onlyOwner {
        _requireInitialized();
        require(strategy != address(0), "YieldVault: strategy=0");
        strategyYieldToken[strategy] = yieldToken;
        emit StrategyYieldTokenUpdated(strategy, yieldToken);
    }

    /// @notice Yield-token amount a sweep would move: holdings valued above
    ///         principal + buffer, expressed back in yield-token units.
    function strategySurplus(address strategy)
        public
        view
        returns (uint256 amount, uint256 holdings, uint256 rate)
    {
        return _strategySurplus(strategy, false);
    }

    function _strategySurplus(address strategy, bool requireFreshPrices)
        internal
        view
        returns (uint256 amount, uint256 holdings, uint256 rate)
    {
        address yieldToken = strategyYieldToken[strategy];
        require(yieldToken != address(0), "YieldVault: yield token unset");

        PriceOracle oracle = PriceOracle(_priceOracle());
        holdings = IERC20(yieldToken).balanceOf(strategy);
        rate = oracle.exchangeRates(yieldToken);
        require(rate > 0, "YieldVault: no exchange rate");

        uint256 reserve = strategyDebt[strategy] + sweepBuffer;

        // (1) Intended amount from the smooth redemption rate (peg assumed).
        uint256 valueInAsset = _mulDiv(holdings, rate, 1e18, false); // yieldToken -> asset, round down
        if (valueInAsset <= reserve) return (0, holdings, rate);
        amount = _mulDiv(valueInAsset - reserve, 1e18, rate, false); // asset -> yieldToken, round down

        // (2) Market floor: after the sweep, holdings valued at the market
        //     yieldToken/asset ratio must still cover reserve. Caps, never raises.
        (uint256 pYield, uint256 yieldUpdatedAt) = oracle.getAssetPriceWithTimestamp(yieldToken); // USD (1e8); reverts if unavailable
        (uint256 pAsset, uint256 assetUpdatedAt) = oracle.getAssetPriceWithTimestamp(asset());    // USD (1e8); reverts if unavailable
        if (requireFreshPrices) {
            _requireFreshPrice(yieldUpdatedAt);
            _requireFreshPrice(assetUpdatedAt);
        }
        uint256 minRetain = _mulDiv(reserve, pAsset, pYield, true); // reserve asset -> yieldToken at market, round up
        uint256 maxByMarket = holdings > minRetain ? holdings - minRetain : 0;
        if (amount > maxByMarket) amount = maxByMarket;

        return (amount, holdings, rate);
    }

    /// @notice Permissionless. Sweeps the strategy's surplus to the fee
    ///         collector.
    function sweepStrategySurplus(address strategy)
        external
        whenNotPaused
        nonReentrant
        returns (uint256 amount)
    {
        _requireInitialized();
        require(approvedStrategies[strategy], "YieldVault: strategy not approved");

        address yieldToken = strategyYieldToken[strategy];
        uint256 holdings;
        uint256 rate;
        (amount, holdings, rate) = _strategySurplus(strategy, true);
        if (amount == 0) return 0;

        address collector = _feeCollector();
        require(
            IERC20(yieldToken).transferFrom(strategy, collector, amount),
            "YieldVault: sweep failed"
        );

        emit StrategySurplusSwept(strategy, yieldToken, collector, amount, holdings, rate);
        return amount;
    }

    function _feeCollector() internal view returns (address) {
        return feeCollector == address(0)
            ? address(0x000000000000000000000000000000000000100d)
            : feeCollector;
    }

    function _priceOracle() internal view returns (address) {
        return priceOracle == address(0)
            ? address(0x0000000000000000000000000000000000001002)
            : priceOracle;
    }

    function _requireFreshPrice(uint256 updatedAt) internal view {
        require(priceMaxAge == 0 || block.timestamp <= updatedAt + priceMaxAge, "YieldVault: stale price");
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    // ---------------------------------------------------------------------
    // Views / helpers
    // ---------------------------------------------------------------------

    function idleAssets() external view returns (uint256) {
        return _idleBalance();
    }

    function freeIdleForInstantWithdrawals() external view returns (uint256) {
        return _freeIdleForInstantWithdrawals();
    }

    function freeIdleForQueueProcessing() external view returns (uint256) {
        return _freeIdleForQueueProcessing();
    }

    function exchangeRate() external view returns (uint256) {
        uint256 supply = activeSupply();
        if (supply == 0) return 1e18;
        return (activeAssets() * 1e18) / supply;
    }

    function pendingAccrual() public view returns (uint256 targetAmount, uint256 fundedAmount) {
        _requireInitialized();
        return _pendingAccrual();
    }

    function projectedExchangeRate() external view returns (uint256) {
        _requireInitialized();
        uint256 supply = activeSupply();
        if (supply == 0) return 1e18;
        (, uint256 fundedAmount) = _pendingAccrual();
        return ((activeAssets() + fundedAmount) * 1e18) / supply;
    }

    function maxDeploy() public view returns (uint256) {
        if (!vaultInitialized || paused()) return 0;

        uint256 freeIdle = _freeIdleForInstantWithdrawals();
        uint256 minIdleRequirement = _minIdleRequirement();
        if (freeIdle <= minIdleRequirement) return 0;
        return freeIdle - minIdleRequirement;
    }

    function _requireInitialized() internal view {
        require(vaultInitialized, "YieldVault: not initialized");
    }

    function _requireAccrualInitialized() internal view {
        require(accrualInitialized, "YieldVault: accrual not initialized");
    }

    function _initializeAccrual() internal {
        require(!accrualInitialized, "YieldVault: accrual already initialized");
        perSecondSavingsRate = 1e27;
        lastAccrual = block.timestamp;
        accrualInitialized = true;
        _checkpointAccrualBase();
        emit AccrualInitialized(perSecondSavingsRate, lastAccrual);
    }

    function _accrue() internal returns (uint256 credited) {
        if (!accrualInitialized) return 0;

        uint256 nowTs = block.timestamp;
        if (nowTs <= lastAccrual) return 0;

        uint256 elapsed = nowTs - lastAccrual;
        uint256 baseAssets = accrualBaseAssets;
        lastAccrual = nowTs;

        if (
            activeSupply() == 0 ||
            baseAssets == 0 ||
            perSecondSavingsRate <= 1e27 ||
            rewardDistributor == address(0)
        ) {
            _checkpointAccrualBase();
            return 0;
        }

        uint256 growthFactor = _rpow(perSecondSavingsRate, elapsed, 1e27);
        uint256 targetAmount = (baseAssets * (growthFactor - 1e27)) / 1e27;
        if (targetAmount == 0) {
            _checkpointAccrualBase();
            return 0;
        }

        credited = _pullAccrualReward(targetAmount);

        _checkpointAccrualBase();
        emit Accrued(rewardDistributor, targetAmount, credited);
        return credited;
    }

    function _pullAccrualReward(uint256 targetAmount) internal returns (uint256 credited) {
        // SolidVM corrupts msg.sender after a caught revert, so callers that use
        // the sender after _accrue must capture it before entering this helper.
        IERC20 token = IERC20(asset());
        uint256 available;
        try token.balanceOf(rewardDistributor) returns (uint256 balance) {
            available = balance;
        } catch {
            return 0;
        }

        try token.allowance(rewardDistributor, address(this)) returns (uint256 approved) {
            if (available > approved) available = approved;
        } catch {
            return 0;
        }
        if (available > targetAmount) available = targetAmount;
        if (available == 0) return 0;

        uint256 beforeBalance;
        try token.balanceOf(address(this)) returns (uint256 balance) {
            beforeBalance = balance;
        } catch {
            return 0;
        }

        try token.transferFrom(rewardDistributor, address(this), available) returns (bool ok) {
            if (!ok) return 0;
        } catch {
            return 0;
        }

        try token.balanceOf(address(this)) returns (uint256 balance) {
            if (balance > beforeBalance) credited = balance - beforeBalance;
        } catch {
            return 0;
        }
        return credited;
    }

    function _pendingAccrual() internal view returns (uint256 targetAmount, uint256 fundedAmount) {
        if (
            !accrualInitialized ||
            block.timestamp <= lastAccrual ||
            activeSupply() == 0 ||
            accrualBaseAssets == 0 ||
            perSecondSavingsRate <= 1e27 ||
            rewardDistributor == address(0)
        ) {
            return (0, 0);
        }

        uint256 growthFactor = _rpow(
            perSecondSavingsRate,
            block.timestamp - lastAccrual,
            1e27
        );
        targetAmount = (accrualBaseAssets * (growthFactor - 1e27)) / 1e27;
        if (targetAmount == 0) return (0, 0);

        fundedAmount = IERC20(asset()).balanceOf(rewardDistributor);
        uint256 allowance = IERC20(asset()).allowance(rewardDistributor, address(this));
        if (fundedAmount > allowance) fundedAmount = allowance;
        if (fundedAmount > targetAmount) fundedAmount = targetAmount;
        return (targetAmount, fundedAmount);
    }

    function _rpow(uint256 x, uint256 n, uint256 base) internal pure returns (uint256 z) {
        if (x == 0) return n == 0 ? base : 0;
        z = (n % 2 == 0) ? base : x;
        uint256 half = base / 2;
        for (n /= 2; n > 0; n /= 2) {
            uint256 xx = x * x;
            x = (xx + half) / base;
            if (n % 2 == 1) {
                uint256 zx = z * x;
                z = (zx + half) / base;
            }
        }
        return z;
    }

    function _checkpointAccrualBase() internal {
        if (accrualInitialized) {
            accrualBaseAssets = activeAssets();
        }
    }

    function _economicAssets() internal view returns (uint256) {
        return _idleBalance() + deployedAssets;
    }

    function _idleBalance() internal view returns (uint256) {
        return IERC20(asset()).balanceOf(address(this));
    }

    /// @dev Idle cash beyond what the open queue is owed. The queue's share stays reserved for
    ///      processQueue, so a small request does not stop instant exits or deployment.
    function _freeIdleForInstantWithdrawals() internal view returns (uint256) {
        uint256 freeIdle = _freeIdleForQueueProcessing();
        uint256 queuedAssets = _convertToAssets(totalQueuedShares, true);
        return freeIdle > queuedAssets ? freeIdle - queuedAssets : 0;
    }

    function _freeIdleForQueueProcessing() internal view returns (uint256) {
        uint256 idle = _idleBalance();
        if (idle <= totalClaimableAssets) return 0;
        return idle - totalClaimableAssets;
    }

    function _minIdleRequirement() internal view returns (uint256) {
        if (minIdleBps == 0) return 0;
        return _mulDiv(activeAssets(), minIdleBps, 10000, true);
    }
}
