import "../../abstract/ERC20/access/Ownable.sol";
import "../../abstract/ERC20/utils/StringUtils.sol";
import "../../libraries/Bridge/NativeBridgeTypes.sol";
import "../Admin/AdminRegistry.sol";
import "../Tokens/Token.sol";
import "../Tokens/TokenFactory.sol";
import "./StratoNativeCustodyVault.sol";
import "../Router/TokenRouter.sol";
import "../../libraries/Router/RouterTypes.sol";

/**
 * @title StratoNativeBridge
 * @notice Separate bridge lifecycle for STRATO-native assets.
 * @notice Keeps native lock/unlock liabilities isolated from the existing MercataBridge flow.
 */
contract record StratoNativeBridge is Ownable {
    using NativeBridgeTypes for *;
    using RouterTypes for *;
    using StringUtils for string;

    struct NativeAssetConfig {
        bool enabled;
        uint256 externalChainId;
        address externalBridge;
        address representationToken;
        string externalName;
        string externalSymbol;
        uint256 maxPerWithdrawal;
        uint256 instantWithdrawalThreshold;
        address stratoToken;
    }

    struct NativeTokenBridgeConfig {
        bool depositsDisabled;
        bool withdrawalsDisabled;
        uint256 maxOutstandingWithdrawal;
    }

    struct NativeUnlockPolicy {
        uint256 capacity;
        uint256 refillRate;
        uint256 consumed;
        uint256 lastRefillAt;
    }

    struct NativeDepositInfo {
        NativeBridgeStatus bridgeStatus;
        string depositId;
        address externalBridge;
        address externalSender;
        string externalTxHash;
        uint256 externalChainId;
        uint256 externalRedemptionId;
        address representationToken;
        uint256 requestedAt;
        address stratoRecipient;
        address stratoToken;
        uint256 stratoTokenAmount;
        uint256 timestamp;
        address actionToken;
        uint256 minFinalOut;
    }

    struct NativeWithdrawalInfo {
        NativeBridgeStatus bridgeStatus;
        string externalTxHash;
        uint256 externalChainId;
        address externalBridge;
        address externalRecipient;
        address representationToken;
        uint256 externalTokenAmount;
        uint256 requestedAt;
        address stratoSender;
        address stratoToken;
        uint256 stratoTokenAmount;
        uint256 timestamp;
        string nativeMintProposalHash;
        uint256 nativeMintNotBefore;
        bool useInstantPath;
        string cancellationProposalHash;
        string cancellationTxHash;
    }

    event PauseToggled(bool depositsPaused, bool withdrawalsPaused);
    event TokenFactoryUpdated(address indexed newFactory, address indexed oldFactory);
    event CustodyVaultUpdated(address indexed newVault, address indexed oldVault);
    event NativeBridgeOperatorUpdated(address indexed previousBridgeOperator, address indexed newBridgeOperator);
    event NativeBridgeGuardianUpdated(address indexed previousGuardian, address indexed newGuardian);
    event NativeTokenBridgeConfigUpdated(
        address indexed stratoToken,
        bool depositsDisabled,
        bool withdrawalsDisabled,
        uint256 maxOutstandingWithdrawal
    );
    event NativeAssetUpdated(
        bool enabled,
        uint256 externalChainId,
        address externalBridge,
        address representationToken,
        string externalName,
        string externalSymbol,
        uint256 maxPerWithdrawal,
        uint256 instantWithdrawalThreshold,
        address stratoToken
    );
    event NativeDepositInitiated(
        string depositId,
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId,
        address externalSender,
        string externalTxHash,
        address stratoRecipient,
        address stratoToken,
        uint256 stratoTokenAmount
    );
    event NativeDepositPendingReview(
        string depositId,
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId
    );
    event NativeDepositCompleted(
        string depositId,
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId,
        address externalSender,
        string externalTxHash,
        address stratoRecipient,
        address stratoToken,
        uint256 stratoTokenAmount
    );
    event NativeDepositAborted(
        string depositId,
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId
    );
    event NativeWithdrawalRequested(
        uint256 indexed withdrawalId,
        uint256 externalChainId,
        address externalBridge,
        address externalRecipient,
        address representationToken,
        address stratoSender,
        address stratoToken,
        uint256 stratoTokenAmount,
        bool useInstantPath
    );
    event NativeWithdrawalPending(uint256 indexed withdrawalId, string externalTxHash);
    event NativeWithdrawalProposalRecorded(uint256 indexed withdrawalId, string nativeMintProposalHash);
    event NativeWithdrawalCompleted(uint256 indexed withdrawalId, string externalTxHash, string nativeMintProposalHash);
    event NativeWithdrawalAborted(uint256 indexed withdrawalId);
    event InstantWithdrawalDelayUpdated(uint256 previousDelaySeconds, uint256 newDelaySeconds);

    uint256 public WITHDRAWAL_ABORT_DELAY = 172800;
    uint256 public INSTANT_WITHDRAWAL_DELAY_SECONDS = 900;
    bool public depositsPaused;
    bool public withdrawalsPaused;
    uint256 public withdrawalCounter;

    address public tokenFactory;
    address public custodyVault;
    address public bridgeOperator;
    address public guardian;

    mapping(address => mapping(uint256 => NativeAssetConfig)) public record assets;
    mapping(address => mapping(uint256 => address)) public record stratoTokenByRepresentation;
    mapping(string => NativeDepositInfo) public record deposits;
    mapping(uint256 => NativeWithdrawalInfo) public record withdrawals;
    mapping(address => NativeTokenBridgeConfig) public record tokenBridgeConfigs;

    address public tokenRouter;
    bool private depositLocked;
    uint256 public constant MAX_ROUTE_STEPS = 6;
    uint256 public constant ROUTE_EXECUTION_DEADLINE = 300;
    mapping(address => mapping(uint256 => bool)) public record autoRouteEnabled;
    mapping(string => string) public record depositRefundTransactions;
    mapping(string => string) public record depositRefundProposals;
    mapping(string => string) public record depositRefundEvidence;
    event NativeDepositRefundEvidence(string depositId, string refundTxHash);
    event NativeDepositReopened(string depositId);
    event NativeDepositRejectedNoFunds(string depositId);
    event NativeDepositRefundRequested(string depositId);
    event NativeDepositRefunded(string depositId, string refundTxHash);
    event NativeDepositRefundProposal(string depositId, string proposalHash);

    event TokenRouterUpdated(address tokenRouter);
    event AutoRouteAvailabilityUpdated(address stratoToken, uint256 externalChainId, bool enabled);
    event AutoRouted(string depositId, string externalTxHash, address stratoRecipient, address sourceToken, uint256 sourceAmount, address finalToken, uint256 finalAmount);
    event DepositActionFailed(string depositId, string externalTxHash, address actionToken, string reason);
    event DepositActionFallback(string depositId, string externalTxHash, address fallbackToken, uint256 fallbackAmount);

    modifier nonReentrantDeposit() {
        require(!depositLocked, "SNB: reentrant deposit");
        depositLocked = true;
        _;
        depositLocked = false;
    }

    function setTokenRouter(address newTokenRouter) external onlyOwner {
        require(newTokenRouter != address(0), "SNB: zero router");
        tokenRouter = newTokenRouter;
        emit TokenRouterUpdated(newTokenRouter);
    }

    function setAutoRouteEnabled(address stratoToken, uint256 externalChainId, bool enabled) external onlyOwner {
        NativeAssetConfig asset = assets[stratoToken][externalChainId];
        require(asset.stratoToken != address(0), "SNB: asset missing");
        if (enabled) {
            require(asset.enabled, "SNB: asset disabled");
            require(!tokenBridgeConfigs[stratoToken].depositsDisabled, "SNB: token deposits disabled");
            require(tokenRouter != address(0), "SNB: router not set");
            require(TokenRouter(tokenRouter).initialized(), "SNB: router not initialized");
        }
        autoRouteEnabled[stratoToken][externalChainId] = enabled;
        emit AutoRouteAvailabilityUpdated(stratoToken, externalChainId, enabled);
    }

    // Settlement verifier state is independent of solver functionality.
    mapping(address => bool) public record settlementVerifiers;
    uint8 public settlementVerifierCount;
    uint8 public settlementVerifierThreshold;
    uint256 public settlementVerifierSetVersion;
    mapping(bytes32 => mapping(address => bool)) public record settlementAttestations;
    mapping(bytes32 => uint8) public record settlementAttestationCounts;

    event SettlementVerifierUpdated(address verifier, bool enabled, uint256 verifierSetVersion);
    event SettlementVerifierThresholdUpdated(uint8 threshold, uint256 verifierSetVersion);
    event SettlementAttested(bytes32 digest, address verifier, uint8 attestationCount);

    // Rate limit on custody released by deposit confirmation. Withdrawal aborts and
    // cancellation refunds return a user's own escrow and are not limited.
    mapping(address => NativeUnlockPolicy) public record unlockPolicies;
    event UnlockPolicyUpdated(address stratoToken, uint256 capacity, uint256 refillRate);
    mapping(uint256 => mapping(address => uint256)) public record redemptionLastProcessedBlocks;
    event NativeRedemptionLastProcessedBlockUpdated(
        uint256 externalChainId,
        address externalBridge,
        uint256 previousBlock,
        uint256 newBlock
    );
    // Smallest withdrawal an asset accepts, in STRATO token units. Zero means no minimum.
    mapping(address => mapping(uint256 => uint256)) public record minPerWithdrawal;
    event MinPerWithdrawalUpdated(address stratoToken, uint256 externalChainId, uint256 minPerWithdrawal);

    function setMinPerWithdrawal(address stratoToken, uint256 externalChainId, uint256 minimum) external onlyOwner {
        NativeAssetConfig asset = assets[stratoToken][externalChainId];
        require(asset.stratoToken != address(0), "SNB: asset missing");
        require(asset.maxPerWithdrawal == 0 || minimum <= asset.maxPerWithdrawal, "SNB: minimum above cap");
        minPerWithdrawal[stratoToken][externalChainId] = minimum;
        emit MinPerWithdrawalUpdated(stratoToken, externalChainId, minimum);
    }

    function setUnlockPolicy(address stratoToken, uint256 capacity, uint256 refillRate) external onlyOwner {
        require(stratoToken != address(0) && capacity > 0 && refillRate > 0 && refillRate <= capacity, "SNB: invalid unlock policy");
        NativeUnlockPolicy policy = unlockPolicies[stratoToken];
        _refillUnlockBucket(policy);
        policy.capacity = capacity;
        policy.refillRate = refillRate;
        emit UnlockPolicyUpdated(stratoToken, capacity, refillRate);
    }

    function setRedemptionLastProcessedBlock(
        uint256 externalChainId,
        address externalBridge,
        uint256 lastProcessedBlock
    ) external onlyOwner {
        require(externalChainId > 0, "SNB: invalid external chain id");
        require(externalBridge != address(0), "SNB: invalid external bridge");
        require(lastProcessedBlock > 0, "SNB: invalid processed block");

        uint256 previousBlock = redemptionLastProcessedBlocks[externalChainId][externalBridge];
        if (previousBlock > 0) {
            require(depositsPaused, "SNB: deposits not paused");
            require(lastProcessedBlock < previousBlock, "SNB: cursor not lowered");
        }

        redemptionLastProcessedBlocks[externalChainId][externalBridge] = lastProcessedBlock;
        emit NativeRedemptionLastProcessedBlockUpdated(
            externalChainId,
            externalBridge,
            previousBlock,
            lastProcessedBlock
        );
    }

    function advanceRedemptionLastProcessedBlock(
        uint256 externalChainId,
        address externalBridge,
        uint256 lastProcessedBlock
    ) external onlyBridgeOperator whenDepositsOpen {
        require(externalChainId > 0, "SNB: invalid external chain id");
        require(externalBridge != address(0), "SNB: invalid external bridge");

        uint256 previousBlock = redemptionLastProcessedBlocks[externalChainId][externalBridge];
        require(previousBlock > 0, "SNB: cursor not initialized");
        require(lastProcessedBlock > previousBlock, "SNB: cursor not advanced");

        redemptionLastProcessedBlocks[externalChainId][externalBridge] = lastProcessedBlock;
        emit NativeRedemptionLastProcessedBlockUpdated(
            externalChainId,
            externalBridge,
            previousBlock,
            lastProcessedBlock
        );
    }

    function _refillUnlockBucket(NativeUnlockPolicy policy) internal {
        uint256 elapsed = block.timestamp - policy.lastRefillAt;
        if (policy.refillRate > 0) {
            policy.consumed = elapsed > policy.consumed / policy.refillRate
                ? 0 : policy.consumed - elapsed * policy.refillRate;
        }
        policy.lastRefillAt = block.timestamp;
    }

    function _unlockDeposit(NativeDepositInfo d, address to) internal returns (uint256) {
        NativeUnlockPolicy policy = unlockPolicies[d.stratoToken];
        _refillUnlockBucket(policy);
        require(policy.capacity > 0 && policy.consumed <= policy.capacity && d.stratoTokenAmount <= policy.capacity - policy.consumed, "SNB: unlock limit exceeded");
        policy.consumed += d.stratoTokenAmount;
        return StratoNativeCustodyVault(custodyVault).unlock(d.stratoToken, to, d.stratoTokenAmount);
    }

    modifier whenDepositsOpen() {
        require(!depositsPaused, "SNB: deposits paused");
        _;
    }

    modifier whenWithdrawalsOpen() {
        require(!withdrawalsPaused, "SNB: withdrawals paused");
        _;
    }

    modifier onlyBridgeOperator() {
        require(msg.sender == owner() || msg.sender == bridgeOperator, "SNB: not bridge operator");
        _;
    }

    modifier onlyGuardian() {
        require(msg.sender == owner() || msg.sender == guardian, "SNB: not guardian");
        _;
    }

    constructor(address initialOwner) Ownable(initialOwner) {}

    function initialize(
        address _tokenFactory,
        address _custodyVault,
        address _bridgeOperator,
        address _guardian
    ) external onlyOwner {
        require(bridgeOperator == address(0), "SNB: already initialized");
        WITHDRAWAL_ABORT_DELAY = 172800;
        INSTANT_WITHDRAWAL_DELAY_SECONDS = 900;
        require(_bridgeOperator != address(0), "SNB: zero operator");
        require(_guardian != address(0), "SNB: zero guardian");

        _setBridgeOperator(_bridgeOperator);
        _setGuardian(_guardian);
        _setTokenFactory(_tokenFactory);
        _setCustodyVault(_custodyVault);
    }

    function setBridgeOperator(address newBridgeOperator) external onlyOwner {
        _setBridgeOperator(newBridgeOperator);
    }

    function _setBridgeOperator(address newBridgeOperator) internal {
        require(newBridgeOperator != address(0), "SNB: zero operator");
        emit NativeBridgeOperatorUpdated(bridgeOperator, newBridgeOperator);
        bridgeOperator = newBridgeOperator;
    }

    function setGuardian(address newGuardian) external onlyOwner {
        _setGuardian(newGuardian);
    }

    function _setGuardian(address newGuardian) internal {
        require(newGuardian != address(0), "SNB: zero guardian");
        emit NativeBridgeGuardianUpdated(guardian, newGuardian);
        guardian = newGuardian;
    }

    function setSettlementVerifier(address verifier, bool enabled) external onlyOwner {
        require(verifier != address(0), "SNB: zero verifier");
        bool currentlyEnabled = settlementVerifiers[verifier];
        if (currentlyEnabled == enabled) {
            return;
        }
        if (enabled) {
            require(settlementVerifierCount < 255, "SNB: too many verifiers");
            settlementVerifierCount++;
        } else {
            require(
                settlementVerifierThreshold < settlementVerifierCount,
                "SNB: threshold exceeds verifiers"
            );
            settlementVerifierCount--;
        }
        settlementVerifiers[verifier] = enabled;
        settlementVerifierSetVersion++;
        emit SettlementVerifierUpdated(verifier, enabled, settlementVerifierSetVersion);
    }

    function setSettlementVerifierThreshold(uint8 threshold) external onlyOwner {
        require(
            threshold > 1 && threshold <= settlementVerifierCount,
            "SNB: invalid verifier threshold"
        );
        if (threshold == settlementVerifierThreshold) {
            return;
        }
        settlementVerifierThreshold = threshold;
        settlementVerifierSetVersion++;
        emit SettlementVerifierThresholdUpdated(threshold, settlementVerifierSetVersion);
    }

    function setInstantWithdrawalDelaySeconds(uint256 newDelaySeconds) external onlyOwner {
        // Compatibility-only setter. This value no longer controls mint timing.
        uint256 previousDelaySeconds = INSTANT_WITHDRAWAL_DELAY_SECONDS;
        INSTANT_WITHDRAWAL_DELAY_SECONDS = newDelaySeconds;
        emit InstantWithdrawalDelayUpdated(previousDelaySeconds, newDelaySeconds);
    }

    function setTokenBridgeConfig(
        address stratoToken,
        bool depositsDisabled,
        bool withdrawalsDisabled,
        uint256 maxOutstandingWithdrawal
    ) external onlyOwner {
        require(stratoToken != address(0), "SNB: invalid strato token");

        tokenBridgeConfigs[stratoToken] = NativeTokenBridgeConfig(
            depositsDisabled,
            withdrawalsDisabled,
            maxOutstandingWithdrawal
        );

        emit NativeTokenBridgeConfigUpdated(
            stratoToken,
            depositsDisabled,
            withdrawalsDisabled,
            maxOutstandingWithdrawal
        );
    }

    function setPause(bool _depositsPaused, bool _withdrawalsPaused) external {
        bool isUnpausingDeposits = depositsPaused && !_depositsPaused;
        bool isUnpausingWithdrawals = withdrawalsPaused && !_withdrawalsPaused;

        if (isUnpausingDeposits || isUnpausingWithdrawals) {
            require(msg.sender == owner(), "SNB: only owner unpauses");
        } else {
            require(
                msg.sender == owner() || msg.sender == guardian,
                "SNB: not guardian"
            );
        }

        depositsPaused = _depositsPaused;
        withdrawalsPaused = _withdrawalsPaused;
        emit PauseToggled(_depositsPaused, _withdrawalsPaused);
    }

    function setTokenFactory(address newFactory) public onlyOwner {
        _setTokenFactory(newFactory);
    }

    function _setTokenFactory(address newFactory) internal {
        require(newFactory != address(0), "SNB: zero factory");
        emit TokenFactoryUpdated(newFactory, tokenFactory);
        tokenFactory = newFactory;
    }

    function setCustodyVault(address newVault) public onlyOwner {
        _setCustodyVault(newVault);
    }

    function _setCustodyVault(address newVault) internal {
        require(newVault != address(0), "SNB: zero vault");
        emit CustodyVaultUpdated(newVault, custodyVault);
        custodyVault = newVault;
    }

    function getDepositId(
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId
    ) public returns (string) {
        require(externalChainId > 0, "SNB: invalid external chain id");
        require(externalBridge != address(0), "SNB: invalid external bridge");
        require(externalRedemptionId > 0, "SNB: invalid redemption id");
        return keccak256(externalChainId, externalBridge, externalRedemptionId);
    }

    function getWithdrawalInfo(
        uint256 id
    ) public returns (
        NativeBridgeStatus bridgeStatus,
        string externalTxHash,
        uint256 externalChainId,
        address externalBridge,
        address externalRecipient,
        address representationToken,
        uint256 externalTokenAmount,
        address stratoSender,
        address stratoToken,
        uint256 stratoTokenAmount,
        uint256 nativeMintNotBefore,
        bool useInstantPath
    ) {
        NativeWithdrawalInfo w = withdrawals[id];
        return (
            w.bridgeStatus,
            w.externalTxHash,
            w.externalChainId,
            w.externalBridge,
            w.externalRecipient,
            w.representationToken,
            w.externalTokenAmount,
            w.stratoSender,
            w.stratoToken,
            w.stratoTokenAmount,
            w.nativeMintNotBefore,
            w.useInstantPath
        );
    }

    function getDepositInfo(
        string depositId
    ) public returns (
        NativeBridgeStatus bridgeStatus,
        string storedDepositId,
        address externalBridge,
        address externalSender,
        string externalTxHash,
        uint256 externalChainId,
        uint256 externalRedemptionId,
        address representationToken,
        address stratoRecipient,
        address stratoToken,
        uint256 stratoTokenAmount
    ) {
        NativeDepositInfo d = deposits[depositId];
        return (
            d.bridgeStatus,
            d.depositId,
            d.externalBridge,
            d.externalSender,
            d.externalTxHash,
            d.externalChainId,
            d.externalRedemptionId,
            d.representationToken,
            d.stratoRecipient,
            d.stratoToken,
            d.stratoTokenAmount
        );
    }

    function getAssetConfig(
        address stratoToken,
        uint256 externalChainId
    ) public returns (
        bool enabled,
        address externalBridge,
        address representationToken,
        string externalName,
        string externalSymbol,
        uint256 maxPerWithdrawal,
        uint256 instantWithdrawalThreshold
    ) {
        NativeAssetConfig asset = assets[stratoToken][externalChainId];
        return (
            asset.enabled,
            asset.externalBridge,
            asset.representationToken,
            asset.externalName,
            asset.externalSymbol,
            asset.maxPerWithdrawal,
            asset.instantWithdrawalThreshold
        );
    }

    function setAsset(
        bool enabled,
        uint256 externalChainId,
        address externalBridge,
        address representationToken,
        string externalName,
        string externalSymbol,
        uint256 maxPerWithdrawal,
        uint256 instantWithdrawalThreshold,
        address stratoToken
    ) external onlyOwner {
        require(externalChainId > 0, "SNB: invalid external chain id");
        require(externalBridge != address(0), "SNB: invalid external bridge");
        require(representationToken != address(0), "SNB: invalid representation token");
        require(bytes(externalName).length > 0, "SNB: invalid external name");
        require(bytes(externalSymbol).length > 0, "SNB: invalid external symbol");
        require(stratoToken != address(0), "SNB: invalid strato token");
        require(
            maxPerWithdrawal == 0 || maxPerWithdrawal >= minPerWithdrawal[stratoToken][externalChainId],
            "SNB: cap below minimum"
        );
        address mappedToken = stratoTokenByRepresentation[representationToken][externalChainId];
        require(mappedToken == address(0) || mappedToken == stratoToken, "SNB: representation already mapped");
        address previousRepresentation = assets[stratoToken][externalChainId].representationToken;
        if (previousRepresentation != address(0) && previousRepresentation != representationToken) {
            delete stratoTokenByRepresentation[previousRepresentation][externalChainId];
        }

        assets[stratoToken][externalChainId] = NativeAssetConfig(
            enabled,
            externalChainId,
            externalBridge,
            representationToken,
            externalName,
            externalSymbol,
            maxPerWithdrawal,
            instantWithdrawalThreshold,
            stratoToken
        );
        stratoTokenByRepresentation[representationToken][externalChainId] = stratoToken;

        emit NativeAssetUpdated(
            enabled,
            externalChainId,
            externalBridge,
            representationToken,
            externalName,
            externalSymbol,
            maxPerWithdrawal,
            instantWithdrawalThreshold,
            stratoToken
        );
    }

    function _requireActiveFactoryToken(address stratoToken) internal view {
        if (TokenFactory(tokenFactory).isFactoryToken(stratoToken)) {
            require(Token(stratoToken).status() == TokenStatus.ACTIVE, "SNB: inactive token");
        }
    }

    function requestWithdrawal(
        uint256 externalChainId,
        address externalRecipient,
        address stratoToken,
        uint256 stratoTokenAmount
    ) external whenWithdrawalsOpen returns (uint256 id) {
        require(externalChainId > 0, "SNB: invalid external chain id");
        require(externalRecipient != address(0), "SNB: invalid external recipient");
        require(stratoToken != address(0), "SNB: invalid strato token");
        require(stratoTokenAmount > 0, "SNB: invalid strato token amount");
        require(custodyVault != address(0), "SNB: vault not set");

        NativeAssetConfig asset = assets[stratoToken][externalChainId];
        require(asset.stratoToken != address(0), "SNB: asset missing");
        require(asset.enabled, "SNB: asset disabled");
        NativeTokenBridgeConfig tokenConfig = tokenBridgeConfigs[stratoToken];
        require(!tokenConfig.withdrawalsDisabled, "SNB: token withdrawals disabled");
        require(
            asset.maxPerWithdrawal == 0 || stratoTokenAmount <= asset.maxPerWithdrawal,
            "SNB: per-withdrawal cap"
        );
        require(stratoTokenAmount >= minPerWithdrawal[stratoToken][externalChainId], "SNB: below minimum");
        _requireActiveFactoryToken(stratoToken);
        require(
            tokenConfig.maxOutstandingWithdrawal == 0
                || StratoNativeCustodyVault(custodyVault).lockedBalance(stratoToken) + stratoTokenAmount
                    <= tokenConfig.maxOutstandingWithdrawal,
            "SNB: aggregate withdrawal cap"
        );

        uint256 actualLockedAmount = StratoNativeCustodyVault(custodyVault).lock(
            stratoToken,
            msg.sender,
            stratoTokenAmount
        );
        require(actualLockedAmount > 0, "SNB: no tokens locked");

        bool useInstantPath = asset.instantWithdrawalThreshold > 0
            && actualLockedAmount <= asset.instantWithdrawalThreshold;

        id = ++withdrawalCounter;
        withdrawals[id] = NativeWithdrawalInfo(
            NativeBridgeStatus.INITIATED,
            "",
            externalChainId,
            asset.externalBridge,
            externalRecipient,
            asset.representationToken,
            actualLockedAmount,
            block.timestamp,
            msg.sender,
            stratoToken,
            actualLockedAmount,
            block.timestamp,
            "",
            0,
            useInstantPath,
            "",
            ""
        );

        emit NativeWithdrawalRequested(
            id,
            externalChainId,
            asset.externalBridge,
            externalRecipient,
            asset.representationToken,
            msg.sender,
            stratoToken,
            actualLockedAmount,
            useInstantPath
        );
    }

    function markWithdrawalPending(uint256 id) public onlyBridgeOperator whenWithdrawalsOpen {
        require(id > 0, "SNB: invalid withdrawal id");

        NativeWithdrawalInfo w = withdrawals[id];
        require(w.bridgeStatus == NativeBridgeStatus.INITIATED, "SNB: bad state");

        w.bridgeStatus = NativeBridgeStatus.PENDING_REVIEW;
        w.timestamp = block.timestamp;
        w.nativeMintNotBefore = block.timestamp;

        emit NativeWithdrawalPending(id, w.externalTxHash);
    }

    function recordWithdrawalProposal(uint256 id, string nativeMintProposalHash) public onlyBridgeOperator whenWithdrawalsOpen {
        require(id > 0, "SNB: invalid withdrawal id");
        require(bytes(nativeMintProposalHash).length > 0, "SNB: invalid proposal hash");

        NativeWithdrawalInfo w = withdrawals[id];
        require(w.bridgeStatus == NativeBridgeStatus.PENDING_REVIEW, "SNB: bad state");
        require(bytes(w.externalTxHash).length == 0, "SNB: tx hash already set");
        require(bytes(w.nativeMintProposalHash).length == 0, "SNB: proposal already set");

        w.nativeMintProposalHash = nativeMintProposalHash.normalizeHex();
        w.timestamp = block.timestamp;

        emit NativeWithdrawalProposalRecorded(id, w.nativeMintProposalHash);
    }

    function getWithdrawalSettlementDigest(
        uint256 id,
        string externalTxHash,
        string nativeMintProposalHash
    ) public returns (bytes32) {
        NativeWithdrawalInfo w = withdrawals[id];
        bytes32 externalTxHashDigest = bytes(externalTxHash).length == 0
            ? keccak256(bytes(""))
            : keccak256(bytes(externalTxHash.normalizeHex()));
        bytes32 proposalHashDigest = bytes(nativeMintProposalHash).length == 0
            ? keccak256(bytes(""))
            : keccak256(bytes(nativeMintProposalHash.normalizeHex()));
        return keccak256(abi.encode(
            keccak256("SNB_WITHDRAWAL_SETTLEMENT_V1"),
            block.chainid,
            address(this),
            settlementVerifierSetVersion,
            id,
            w.externalChainId,
            w.externalBridge,
            w.externalRecipient,
            w.representationToken,
            w.externalTokenAmount,
            w.stratoSender,
            w.stratoToken,
            w.stratoTokenAmount,
            externalTxHashDigest,
            proposalHashDigest
        ));
    }

    function attestWithdrawalSettlement(
        uint256 id,
        string externalTxHash,
        string nativeMintProposalHash
    ) external {
        NativeWithdrawalInfo w = withdrawals[id];
        require(
            w.bridgeStatus == NativeBridgeStatus.PENDING_REVIEW ||
                w.bridgeStatus == NativeBridgeStatus.CANCELLATION_PENDING,
            "SNB: bad state"
        );
        require(bytes(externalTxHash).length > 0, "SNB: invalid external tx hash");
        if (bytes(w.nativeMintProposalHash).length > 0) {
            require(
                w.nativeMintProposalHash == nativeMintProposalHash.normalizeHex(),
                "SNB: proposal mismatch"
            );
        }
        _recordSettlementAttestation(
            getWithdrawalSettlementDigest(id, externalTxHash, nativeMintProposalHash)
        );
    }

    function finalizeWithdrawal(
        uint256 id,
        string externalTxHash,
        string nativeMintProposalHash
    ) public whenWithdrawalsOpen {
        require(id > 0, "SNB: invalid withdrawal id");
        require(bytes(externalTxHash).length > 0, "SNB: invalid external tx hash");

        NativeWithdrawalInfo w = withdrawals[id];
        require(w.bridgeStatus == NativeBridgeStatus.PENDING_REVIEW || w.bridgeStatus == NativeBridgeStatus.CANCELLATION_PENDING, "SNB: bad state");
        require(bytes(w.externalTxHash).length == 0, "SNB: tx hash already set");
        _requireSettlementAttestations(
            getWithdrawalSettlementDigest(id, externalTxHash, nativeMintProposalHash)
        );

        string normalizedExternalTxHash = externalTxHash.normalizeHex();
        w.externalTxHash = normalizedExternalTxHash;

        if (bytes(nativeMintProposalHash).length > 0) {
            string normalizedProposalHash = nativeMintProposalHash.normalizeHex();
            if (bytes(w.nativeMintProposalHash).length > 0) {
                require(w.nativeMintProposalHash == normalizedProposalHash, "SNB: proposal mismatch");
            } else {
                w.nativeMintProposalHash = normalizedProposalHash;
                emit NativeWithdrawalProposalRecorded(id, w.nativeMintProposalHash);
            }
        }

        w.bridgeStatus = NativeBridgeStatus.COMPLETED;
        w.timestamp = block.timestamp;

        emit NativeWithdrawalCompleted(id, w.externalTxHash, w.nativeMintProposalHash);
    }

    event NativeWithdrawalCancellationRequested(uint256 id);
    event NativeWithdrawalCancellationProposal(uint256 id, string proposalHash);
    event NativeWithdrawalCancellationEvidence(uint256 id, string txHash);

    function requestWithdrawalCancellation(uint256 id) external onlyOwner {
        _requestWithdrawalCancellation(id);
    }

    function requestUserWithdrawalCancellation(uint256 id) external {
        NativeWithdrawalInfo w = withdrawals[id];
        require(msg.sender == w.stratoSender, "SNB: not sender");
        require(block.timestamp >= w.requestedAt + WITHDRAWAL_ABORT_DELAY, "SNB: wait 48h");
        _requestWithdrawalCancellation(id);
    }

    function _requestWithdrawalCancellation(uint256 id) internal {
        NativeWithdrawalInfo w = withdrawals[id];
        require(w.bridgeStatus == NativeBridgeStatus.PENDING_REVIEW, "SNB: not pending");
        require(bytes(w.externalTxHash).length == 0, "SNB: external tx set");
        w.bridgeStatus = NativeBridgeStatus.CANCELLATION_PENDING;
        w.timestamp = block.timestamp;
        emit NativeWithdrawalCancellationRequested(id);
    }

    function recordWithdrawalCancellationProposal(uint256 id, string proposalHash) external onlyBridgeOperator {
        NativeWithdrawalInfo w = withdrawals[id];
        require(w.bridgeStatus == NativeBridgeStatus.CANCELLATION_PENDING, "SNB: no cancellation requested");
        require(bytes(proposalHash).length > 0, "SNB: missing proposal");
        w.cancellationProposalHash = proposalHash.normalizeHex();
        emit NativeWithdrawalCancellationProposal(id, w.cancellationProposalHash);
    }

    function recordWithdrawalCancellationEvidence(uint256 id, string txHash) external onlyBridgeOperator {
        NativeWithdrawalInfo w = withdrawals[id];
        require(w.bridgeStatus == NativeBridgeStatus.CANCELLATION_PENDING, "SNB: no cancellation requested");
        require(bytes(txHash).length == 64 || bytes(txHash).length == 66, "SNB: invalid cancellation hash");
        w.cancellationTxHash = txHash.normalizeHex();
        emit NativeWithdrawalCancellationEvidence(id, w.cancellationTxHash);
    }

    function getWithdrawalCancellationDigest(
        uint256 id,
        string cancellationTxHash
    ) public returns (bytes32) {
        NativeWithdrawalInfo w = withdrawals[id];
        return keccak256(abi.encode(
            keccak256("SNB_WITHDRAWAL_CANCELLATION_V1"),
            block.chainid,
            address(this),
            settlementVerifierSetVersion,
            id,
            w.externalChainId,
            w.externalBridge,
            w.externalRecipient,
            w.representationToken,
            w.externalTokenAmount,
            w.stratoSender,
            w.stratoToken,
            w.stratoTokenAmount,
            keccak256(bytes(cancellationTxHash.normalizeHex()))
        ));
    }

    function attestWithdrawalCancellation(
        uint256 id,
        string cancellationTxHash
    ) external {
        NativeWithdrawalInfo w = withdrawals[id];
        require(
            w.bridgeStatus == NativeBridgeStatus.CANCELLATION_PENDING,
            "SNB: no cancellation requested"
        );
        require(
            bytes(w.cancellationTxHash).length > 0 &&
                w.cancellationTxHash == cancellationTxHash.normalizeHex(),
            "SNB: cancellation evidence mismatch"
        );
        _recordSettlementAttestation(
            getWithdrawalCancellationDigest(id, cancellationTxHash)
        );
    }

    function refundCanceledWithdrawal(uint256 id, string cancellationTxHash) external {
        NativeWithdrawalInfo w = withdrawals[id];
        require(w.bridgeStatus == NativeBridgeStatus.CANCELLATION_PENDING, "SNB: no cancellation requested");
        require(bytes(w.cancellationTxHash).length > 0 && w.cancellationTxHash == cancellationTxHash.normalizeHex(), "SNB: cancellation evidence mismatch");
        require(bytes(w.externalTxHash).length == 0, "SNB: external tx set");
        _requireSettlementAttestations(
            getWithdrawalCancellationDigest(id, cancellationTxHash)
        );
        w.bridgeStatus = NativeBridgeStatus.ABORTED;
        w.timestamp = block.timestamp;
        uint256 amount = StratoNativeCustodyVault(custodyVault).unlock(w.stratoToken, w.stratoSender, w.stratoTokenAmount);
        require(amount > 0, "SNB: no tokens unlocked");
        emit NativeWithdrawalAborted(id);
    }

    function abortWithdrawal(uint256 id) public {
        require(id > 0, "SNB: invalid withdrawal id");
        require(custodyVault != address(0), "SNB: vault not set");

        NativeWithdrawalInfo w = withdrawals[id];
        uint256 currentTimestamp = block.timestamp;

        bool isAuthorizedAbort = false;
        try {
            isAuthorizedAbort = AdminRegistry(owner()).isWhitelisted(address(this), "abortWithdrawal", msg.sender);
        } catch {
            isAuthorizedAbort = false;
        }
        if (isAuthorizedAbort) {
            require(
                w.bridgeStatus == NativeBridgeStatus.INITIATED,
                "SNB: not abortable"
            );
        } else {
            require(msg.sender == w.stratoSender, "SNB: not sender");
            require(w.bridgeStatus == NativeBridgeStatus.INITIATED, "SNB: not abortable");
            require(currentTimestamp >= w.requestedAt + WITHDRAWAL_ABORT_DELAY, "SNB: wait 48h");
        }
        require(bytes(w.externalTxHash).length == 0, "SNB: external tx set");

        w.bridgeStatus = NativeBridgeStatus.ABORTED;
        w.timestamp = currentTimestamp;

        uint256 actualUnlockedAmount = StratoNativeCustodyVault(custodyVault).unlock(
            w.stratoToken,
            w.stratoSender,
            w.stratoTokenAmount
        );
        require(actualUnlockedAmount > 0, "SNB: no tokens unlocked");

        emit NativeWithdrawalAborted(id);
    }

    function recordDeposit(
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId,
        address externalSender,
        string externalTxHash,
        address representationToken,
        address stratoRecipient,
        uint256 stratoTokenAmount
    ) public onlyBridgeOperator whenDepositsOpen {
        require(externalChainId > 0, "SNB: invalid external chain id");
        require(externalBridge != address(0), "SNB: invalid external bridge");
        require(externalRedemptionId > 0, "SNB: invalid redemption id");
        require(externalSender != address(0), "SNB: invalid external sender");
        require(bytes(externalTxHash).length > 0, "SNB: invalid external tx hash");
        require(representationToken != address(0), "SNB: invalid representation token");
        require(stratoRecipient != address(0), "SNB: invalid strato recipient");
        require(stratoTokenAmount > 0, "SNB: invalid strato token amount");

        string depositId = getDepositId(
            externalChainId,
            externalBridge,
            externalRedemptionId
        );
        string normalizedTxHash = externalTxHash.normalizeHex();
        NativeDepositInfo existingDeposit = deposits[depositId];
        require(existingDeposit.bridgeStatus == NativeBridgeStatus.NONE, "SNB: duplicate deposit");

        address stratoToken = stratoTokenByRepresentation[representationToken][externalChainId];
        require(stratoToken != address(0), "SNB: asset missing");

        NativeAssetConfig asset = assets[stratoToken][externalChainId];
        require(asset.enabled, "SNB: asset disabled");
        require(!tokenBridgeConfigs[stratoToken].depositsDisabled, "SNB: token deposits disabled");
        require(asset.externalBridge == externalBridge, "SNB: wrong external bridge");
        require(asset.representationToken == representationToken, "SNB: wrong representation token");

        deposits[depositId] = NativeDepositInfo(
            NativeBridgeStatus.INITIATED,
            depositId,
            externalBridge,
            externalSender,
            normalizedTxHash,
            externalChainId,
            externalRedemptionId,
            representationToken,
            block.timestamp,
            stratoRecipient,
            stratoToken,
            stratoTokenAmount,
            block.timestamp,
            address(0),
            0
        );

        emit NativeDepositInitiated(
            depositId,
            externalChainId,
            externalBridge,
            externalRedemptionId,
            externalSender,
            normalizedTxHash,
            stratoRecipient,
            stratoToken,
            stratoTokenAmount
        );
    }

    function recordDepositWithRoute(
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId,
        address externalSender,
        string externalTxHash,
        address representationToken,
        address stratoRecipient,
        uint256 stratoTokenAmount,
        address actionToken,
        uint256 minFinalOut
    ) external onlyBridgeOperator whenDepositsOpen {
        require(actionToken != address(0) && minFinalOut > 0, "SNB: invalid route intent");
        recordDeposit(externalChainId, externalBridge, externalRedemptionId, externalSender,
            externalTxHash, representationToken, stratoRecipient, stratoTokenAmount);
        NativeDepositInfo d = deposits[getDepositId(externalChainId, externalBridge, externalRedemptionId)];
        d.actionToken = actionToken;
        d.minFinalOut = minFinalOut;
    }

    function reviewDeposit(
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId
    ) external onlyBridgeOperator whenDepositsOpen {
        string depositId = getDepositId(
            externalChainId,
            externalBridge,
            externalRedemptionId
        );
        NativeDepositInfo d = deposits[depositId];
        require(d.bridgeStatus == NativeBridgeStatus.INITIATED, "SNB: bad state");

        d.bridgeStatus = NativeBridgeStatus.PENDING_REVIEW;
        d.timestamp = block.timestamp;

        emit NativeDepositPendingReview(
            depositId,
            externalChainId,
            externalBridge,
            externalRedemptionId
        );
    }

    function getDepositSettlementDigest(
        string depositId
    ) public returns (bytes32) {
        NativeDepositInfo d = deposits[depositId];
        return keccak256(abi.encode(
            keccak256("SNB_DEPOSIT_SETTLEMENT_V1"),
            block.chainid,
            address(this),
            settlementVerifierSetVersion,
            keccak256(bytes(depositId)),
            d.externalChainId,
            d.externalBridge,
            d.externalRedemptionId,
            d.externalSender,
            keccak256(bytes(d.externalTxHash)),
            d.representationToken,
            d.requestedAt,
            d.stratoRecipient,
            d.stratoToken,
            d.stratoTokenAmount,
            d.actionToken,
            d.minFinalOut
        ));
    }

    function attestDepositSettlement(string depositId) external {
        NativeDepositInfo d = deposits[depositId];
        require(
            d.bridgeStatus == NativeBridgeStatus.INITIATED ||
                d.bridgeStatus == NativeBridgeStatus.PENDING_REVIEW,
            "SNB: bad state"
        );
        _recordSettlementAttestation(getDepositSettlementDigest(depositId));
    }

    function confirmDeposit(
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId
    ) external onlyBridgeOperator whenDepositsOpen nonReentrantDeposit {
        NativeDepositInfo d = deposits[getDepositId(externalChainId, externalBridge, externalRedemptionId)];
        require(d.actionToken == address(0), "SNB: routed confirmation required");
        _requireConfirmable(d);
        _requireSettlementAttestations(getDepositSettlementDigest(d.depositId));
        uint256 actualUnlockedAmount = _unlockDeposit(d, d.stratoRecipient);
        _completeDeposit(d, actualUnlockedAmount);
    }

    function confirmDepositWithRoute(
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId,
        RouteStep[] steps
    ) external onlyBridgeOperator whenDepositsOpen nonReentrantDeposit {
        string depositId = getDepositId(externalChainId, externalBridge, externalRedemptionId);
        NativeDepositInfo d = deposits[depositId];
        _requireConfirmable(d);
        _requireSettlementAttestations(getDepositSettlementDigest(depositId));
        require(d.actionToken != address(0) && d.minFinalOut > 0, "SNB: no route intent");
        // Custody failures must revert settlement; only routing failures may fall back.
        uint256 sourceAmount = _unlockDeposit(d, address(this));
        require(sourceAmount > 0, "SNB: no tokens unlocked");
        d.bridgeStatus = NativeBridgeStatus.COMPLETED;
        try _executeDepositRoute(d, sourceAmount, steps) returns (uint256 finalAmount) {
            emit AutoRouted(d.depositId, d.externalTxHash, d.stratoRecipient,
                d.stratoToken, sourceAmount, d.actionToken, finalAmount);
        } catch Error(string reason) {
            _routeFallback(d, sourceAmount, reason);
        } catch {
            _routeFallback(d, sourceAmount, "Unknown token router error");
        }
        _completeDeposit(d, sourceAmount);
    }

    function confirmDepositFallback(
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId
    ) external onlyBridgeOperator whenDepositsOpen nonReentrantDeposit {
        string depositId = getDepositId(externalChainId, externalBridge, externalRedemptionId);
        NativeDepositInfo d = deposits[depositId];
        _requireConfirmable(d);
        _requireSettlementAttestations(getDepositSettlementDigest(depositId));
        require(d.actionToken != address(0) && d.minFinalOut > 0, "SNB: no route intent");
        uint256 actualUnlockedAmount = _unlockDeposit(d, d.stratoRecipient);
        emit DepositActionFailed(
            d.depositId,
            d.externalTxHash,
            d.actionToken,
            "SNB: route unavailable"
        );
        emit DepositActionFallback(
            d.depositId,
            d.externalTxHash,
            d.stratoToken,
            actualUnlockedAmount
        );
        _completeDeposit(d, actualUnlockedAmount);
    }

    function _executeDepositRoute(NativeDepositInfo d, uint256 sourceAmount, RouteStep[] steps) internal returns (uint256) {
        require(autoRouteEnabled[d.stratoToken][d.externalChainId], "SNB: auto route disabled");
        require(tokenRouter != address(0), "SNB: router not set");
        require(steps.length > 0 && steps.length <= MAX_ROUTE_STEPS, "SNB: route unavailable");
        require(IERC20(d.stratoToken).approve(tokenRouter, sourceAmount), "SNB: approval failed");
        RouteStepData[] data = new RouteStepData[](steps.length);
        for (uint256 i = 0; i < steps.length; i++) {
            data[i] = RouterTypes.toStepData(steps[i]);
        }
        uint256 finalAmount = TokenRouter(tokenRouter).executeRouteWithActions(
            d.stratoToken, d.actionToken, sourceAmount, d.stratoRecipient, data,
            block.timestamp + ROUTE_EXECUTION_DEADLINE, d.minFinalOut
        );
        require(finalAmount >= d.minFinalOut, "SNB: route under minimum");
        require(IERC20(d.stratoToken).approve(tokenRouter, 0), "SNB: approval cleanup failed");
        return finalAmount;
    }

    function _routeFallback(NativeDepositInfo d, uint256 amount, string reason) internal {
        emit DepositActionFailed(d.depositId, d.externalTxHash, d.actionToken, reason);
        uint256 beforeBalance = IERC20(d.stratoToken).balanceOf(d.stratoRecipient);
        require(IERC20(d.stratoToken).transfer(d.stratoRecipient, amount), "SNB: fallback transfer failed");
        uint256 received = IERC20(d.stratoToken).balanceOf(d.stratoRecipient) - beforeBalance;
        require(received > 0, "SNB: empty fallback");
        emit DepositActionFallback(d.depositId, d.externalTxHash, d.stratoToken, received);
    }

    function _requireConfirmable(NativeDepositInfo d) internal {
        require(custodyVault != address(0), "SNB: vault not set");
        require(d.bridgeStatus == NativeBridgeStatus.INITIATED || d.bridgeStatus == NativeBridgeStatus.PENDING_REVIEW, "SNB: bad state");
    }

    function _completeDeposit(NativeDepositInfo d, uint256 amount) internal {
        require(amount > 0, "SNB: no tokens unlocked");
        d.bridgeStatus = NativeBridgeStatus.COMPLETED;
        d.timestamp = block.timestamp;
        emit NativeDepositCompleted(d.depositId, d.externalChainId, d.externalBridge,
            d.externalRedemptionId, d.externalSender, d.externalTxHash, d.stratoRecipient,
            d.stratoToken, amount);
    }

    function rejectDepositNoFunds(string depositId) external onlyOwner {
        NativeDepositInfo d = deposits[depositId];
        require(d.bridgeStatus == NativeBridgeStatus.PENDING_REVIEW || d.bridgeStatus == NativeBridgeStatus.ABORTED, "SNB: not reviewable");
        d.bridgeStatus = NativeBridgeStatus.REJECTED_NO_FUNDS;
        d.timestamp = block.timestamp;
        emit NativeDepositRejectedNoFunds(depositId);
    }

    function reopenDeposit(string depositId) external onlyOwner {
        NativeDepositInfo d = deposits[depositId];
        require(d.bridgeStatus == NativeBridgeStatus.ABORTED, "SNB: not rejected");
        d.bridgeStatus = NativeBridgeStatus.PENDING_REVIEW;
        d.timestamp = block.timestamp;
        emit NativeDepositReopened(depositId);
    }

    function requestDepositRefund(string depositId) external onlyOwner {
        NativeDepositInfo d = deposits[depositId];
        require(d.bridgeStatus == NativeBridgeStatus.INITIATED || d.bridgeStatus == NativeBridgeStatus.PENDING_REVIEW ||
            d.bridgeStatus == NativeBridgeStatus.ABORTED, "SNB: not refundable");
        d.bridgeStatus = NativeBridgeStatus.REFUND_PENDING;
        d.timestamp = block.timestamp;
        emit NativeDepositRefundRequested(depositId);
    }

    function recordDepositRefundEvidence(string depositId, string refundTxHash) external onlyBridgeOperator {
        require(deposits[depositId].bridgeStatus == NativeBridgeStatus.REFUND_PENDING, "SNB: not refund pending");
        require(refundTxHash.length > 0, "SNB: empty refund hash");
        depositRefundEvidence[depositId] = refundTxHash.normalizeHex();
        emit NativeDepositRefundEvidence(depositId, refundTxHash.normalizeHex());
    }

    function getDepositRefundDigest(
        string depositId,
        string refundTxHash
    ) public returns (bytes32) {
        NativeDepositInfo d = deposits[depositId];
        return keccak256(abi.encode(
            keccak256("SNB_DEPOSIT_REFUND_V1"),
            block.chainid,
            address(this),
            settlementVerifierSetVersion,
            depositId,
            d.externalChainId,
            d.externalBridge,
            d.externalRedemptionId,
            d.representationToken,
            d.externalSender,
            d.stratoToken,
            d.stratoTokenAmount,
            refundTxHash.normalizeHex()
        ));
    }

    function attestDepositRefund(string depositId, string refundTxHash) external {
        require(
            deposits[depositId].bridgeStatus == NativeBridgeStatus.REFUND_PENDING,
            "SNB: not refund pending"
        );
        require(refundTxHash.length > 0, "SNB: empty refund hash");
        require(
            depositRefundEvidence[depositId] == refundTxHash.normalizeHex(),
            "SNB: refund evidence changed"
        );
        _recordSettlementAttestation(
            getDepositRefundDigest(depositId, refundTxHash)
        );
    }

    function finalizeDepositRefund(string depositId, string refundTxHash) external {
        NativeDepositInfo d = deposits[depositId];
        require(d.bridgeStatus == NativeBridgeStatus.REFUND_PENDING, "SNB: not refund pending");
        require(refundTxHash.length > 0, "SNB: empty refund hash");
        require(depositRefundEvidence[depositId] == refundTxHash.normalizeHex(), "SNB: refund evidence changed");
        _requireSettlementAttestations(
            getDepositRefundDigest(depositId, refundTxHash)
        );
        d.bridgeStatus = NativeBridgeStatus.REFUNDED;
        d.timestamp = block.timestamp;
        depositRefundTransactions[depositId] = refundTxHash.normalizeHex();
        // Restoring the external representation keeps the original STRATO custody locked.
        emit NativeDepositRefunded(depositId, refundTxHash.normalizeHex());
    }

    function _requireSettlementAttestations(bytes32 digest) internal {
        require(
            settlementVerifierThreshold > 1,
            "SNB: verifier threshold not set"
        );
        require(
            settlementAttestationCounts[digest] >= settlementVerifierThreshold,
            "SNB: insufficient verifier attestations"
        );
    }

    function _recordSettlementAttestation(bytes32 digest) internal {
        require(settlementVerifiers[msg.sender], "SNB: not settlement verifier");
        if (settlementAttestations[digest][msg.sender]) {
            return;
        }
        settlementAttestations[digest][msg.sender] = true;
        uint8 count = settlementAttestationCounts[digest] + 1;
        settlementAttestationCounts[digest] = count;
        emit SettlementAttested(digest, msg.sender, count);
    }

    function recordDepositRefundProposal(string depositId, string proposalHash) external onlyBridgeOperator {
        require(deposits[depositId].bridgeStatus == NativeBridgeStatus.REFUND_PENDING, "SNB: not refund pending");
        require(proposalHash.length > 0, "SNB: empty proposal hash");
        depositRefundProposals[depositId] = proposalHash.normalizeHex();
        emit NativeDepositRefundProposal(depositId, proposalHash.normalizeHex());
    }

    function abortDeposit(
        uint256 externalChainId,
        address externalBridge,
        uint256 externalRedemptionId
    ) external onlyBridgeOperator whenDepositsOpen {
        string depositId = getDepositId(
            externalChainId,
            externalBridge,
            externalRedemptionId
        );
        NativeDepositInfo d = deposits[depositId];
        require(
            d.bridgeStatus == NativeBridgeStatus.INITIATED || d.bridgeStatus == NativeBridgeStatus.PENDING_REVIEW,
            "SNB: bad state"
        );

        d.bridgeStatus = NativeBridgeStatus.ABORTED;
        d.timestamp = block.timestamp;

        emit NativeDepositAborted(
            depositId,
            externalChainId,
            externalBridge,
            externalRedemptionId
        );
    }
}
