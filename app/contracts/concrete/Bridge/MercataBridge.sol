import "../../abstract/ERC20/access/Ownable.sol";
import "../../abstract/ERC20/IERC20.sol";
import "../../abstract/ERC20/utils/StringUtils.sol";
import "../Tokens/TokenFactory.sol";
import "../Tokens/Token.sol";
import "../Admin/AdminRegistry.sol";
import "../../libraries/Bridge/BridgeTypes.sol";
import "../Lending/LendingRegistry.sol";
import "../Metals/MetalForge.sol";
import "../Pools/DirectMintPSM.sol";
import "../Savings/SaveUSDSTVault.sol";

/**
 * @title MercataBridge
 * @dev Complete bridge system for STRATO <-> External EVM value tunnel
 * @notice Manages deposit and withdrawal workflows with decimal conversion
 * @notice Implements the core logic for cross-chain token bridging
 * @notice Supports multiple external chains and token configurations
 */
contract record MercataBridge is Ownable {
    /// @notice Enables BridgeTypes library functions for all types
    /// @dev Allows direct access to BridgeTypes utility functions without explicit library calls
    using BridgeTypes for *;
    using StringUtils for string;

    /* ===================================================================== */
    /*                                EVENTS                                 */
    /* ===================================================================== */

    // ───────────── Admin related events ─────────────
    /// @notice Emitted when pause states are toggled for deposits and withdrawals
    event PauseToggled(bool depositsPaused, bool withdrawalsPaused);

    /// @notice Emitted when the token factory address is updated
    event TokenFactoryUpdated(address newFactory, address oldFactory);

    /// @notice Emitted when the lending registry address is updated
    event LendingRegistryUpdated(address newRegistry, address oldRegistry);

    /// @notice Emitted when the USDST address is updated
    event USDSTAddressUpdated(address newAddress, address oldAddress);

    /// @notice Emitted when a chain's enabled state is toggled
    event ChainToggled(bool enabled, uint256 externalChainId);

    /// @notice Emitted when an asset's enabled state is toggled
    event AssetToggled(bool enabled, uint256 externalChainId, address externalToken);

    /// @notice Emitted when the hot withdrawal threshold is updated
    event HotWithdrawalThresholdUpdated(uint256 chainId, address token, uint256 newThreshold, uint256 oldThreshold);

    // ───────────── Deposit & withdrawal related events ─────────────
    /// @notice Emitted when a deposit is aborted by the owner
    event DepositAborted(uint256 srcChainId, string srcTxHash);

    /// @notice Emitted when a deposit is completed
    /// @param externalChainId The external chain identifier where the deposit occurred
    /// @param externalSender The address that sent the transaction on the external chain
    /// @param externalTxHash The transaction hash on the external chain
    /// @param stratoRecipient The STRATO address to receive the minted tokens
    /// @param stratoToken The source STRATO route token for the bridge entitlement
    /// @param stratoTokenAmount The source STRATO route-token amount
    event DepositCompleted(uint256 externalChainId, address externalSender, string externalTxHash, address stratoRecipient, address stratoToken, uint256 stratoTokenAmount);

    /// @notice Emitted when a deposit is initiated
    /// @param externalChainId The external chain identifier where the deposit occurred
    /// @param externalSender The address that sent the transaction on the external chain
    /// @param externalTxHash The transaction hash on the external chain
    /// @param stratoRecipient The STRATO address to receive the minted tokens
    /// @param stratoToken The STRATO token address that will be minted
    /// @param stratoTokenAmount The amount of STRATO tokens to be minted
    event DepositInitiated(uint256 externalChainId, address externalSender, string externalTxHash, address stratoRecipient, address stratoToken, uint256 stratoTokenAmount);

    /// @notice Emitted when a deposit requires manual review
    event DepositPendingReview(uint256 srcChainId, string srcTxHash);

    /// @notice Emitted when a relayer-reported deposit cannot be minted as requested
    /// @dev The deposit is stored as QUARANTINED so the obligation stays on-chain; governance
    ///      resolves it with rerouteDeposit or abortDeposit
    event DepositQuarantined(uint256 externalChainId, address externalSender, string externalTxHash, address stratoRecipient, address targetStratoToken, uint256 externalTokenAmount, uint256 depositId, string reason);

    /// @notice Emitted when governance points a quarantined deposit at a different STRATO token
    event DepositRerouted(uint256 externalChainId, string externalTxHash, address oldStratoToken, address newStratoToken, uint256 oldStratoTokenAmount, uint256 newStratoTokenAmount);

    /// @notice Emitted when a withdrawal is aborted and funds are refunded
    event WithdrawalAborted(uint256 withdrawalId);

    /// @notice Emitted when a withdrawal is completed and tokens are burned
    event WithdrawalCompleted(uint256 withdrawalId, address user, address stratoToken, uint256 stratoTokenAmount);

    /// @notice Emitted when a withdrawal is pending custody transaction
    event WithdrawalPending(string custodyTxHash, uint256 withdrawalId);

    /// @notice Emitted when a user requests a withdrawal
    /// @param dest The external recipient address on the destination chain
    /// @param destChainId The external chain identifier where tokens should be sent
    /// @param externalTokenAmount The amount of external tokens to be sent
    /// @param stratoTokenAmount The amount of STRATO tokens escrowed
    /// @param token The STRATO token address that was escrowed
    /// @param user The address that requested the withdrawal
    /// @param withdrawalId The unique withdrawal identifier
    event WithdrawalRequested(address dest, uint256 destChainId, uint256 externalTokenAmount, uint256 stratoTokenAmount, address token, address user, uint256 withdrawalId, bool useHotWallet);

    /// @notice Emitted when governance cancels a withdrawal and moves its escrow to a triage wallet
    /// @dev custodyTxHash is non-empty when the withdrawal was already PENDING_REVIEW: that custody
    ///      transaction must also be rejected on the external chain, or the recipient is paid there too
    event WithdrawalSwept(uint256 withdrawalId, address stratoSender, address stratoToken, uint256 stratoTokenAmount, address triageWallet, string custodyTxHash);

    // ───────────── Registry related events ─────────────
    /// @notice Emitted when chain configuration is updated
    event ChainUpdated(string chainName, address custody, bool enabled, uint256 externalChainId, uint256 lastProcessedBlock, address router, address hotWallet);

    /// @notice Emitted when the last processed block is updated for a chain
    event LastProcessedBlockUpdated(uint256 externalChainId, uint256 lastProcessedBlock);

    /// @notice Emitted during emergency block rollback operations
    event EmergencyBlockRollback(uint256 externalChainId, uint256 lastProcessedBlock);

    /// @notice Emitted when asset configuration is updated for a chain
    /// @param enabled Whether the asset is enabled for bridge operations
    /// @param externalChainId The external chain identifier
    /// @param externalDecimals The number of decimals for the external token
    /// @param externalName The name of the external token
    /// @param externalSymbol The symbol of the external token
    /// @param externalToken The address of the external token contract
    /// @param maxPerWithdrawal Maximum amount per withdrawal (0 = unlimited)
    /// @param stratoToken The corresponding STRATO token address
    event AssetUpdated(bool enabled, uint256 externalChainId, uint256 externalDecimals, string externalName, string externalSymbol, address externalToken, uint256 maxPerWithdrawal, address stratoToken);

    /// @notice Emitted when the metal forge address is updated
    event MetalForgeUpdated(address newForge, address oldForge);

    /// @notice Emitted when the direct-mint PSM address is updated
    event DirectMintPsmUpdated(address newPsm, address oldPsm);

    /// @notice Emitted when the SaveUSDST vault address is updated
    event SaveUsdstVaultUpdated(address newVault, address oldVault);

    event DepositActionAvailabilityUpdated(
        address externalToken,
        uint256 externalChainId,
        address targetStratoToken,
        uint256 action,
        bool enabled
    );

    /// @notice Emitted when a user requests a post-deposit action
    event DepositActionRequested(address user, uint256 externalChainId, string externalTxHash, DepositAction action, address targetToken);

    /// @notice Emitted when a deposit is auto saved to the lending pool
    event AutoSaved(uint256 externalChainId, string externalTxHash, uint256 mintedAmount, uint256 mTokenAmount);

    /// @notice Emitted when a deposit is auto forged into metal
    event AutoForged(uint256 externalChainId, string externalTxHash, address payToken, uint256 payAmount, address metalToken, uint256 metalAmount);

    event AutoSavedUSDST(
        uint256 externalChainId,
        string externalTxHash,
        address recipient,
        address sourceToken,
        uint256 sourceAmount,
        uint256 usdstAmount,
        address saveToken,
        uint256 shares
    );

    event AutoForgedViaPSM(
        uint256 externalChainId,
        string externalTxHash,
        address recipient,
        address sourceToken,
        uint256 sourceAmount,
        uint256 usdstAmount,
        address metalToken,
        uint256 metalAmount
    );

    event DepositActionFallback(
        uint256 externalChainId,
        string externalTxHash,
        address recipient,
        uint256 action,
        address actionToken,
        address fallbackToken,
        uint256 fallbackAmount
    );

    /* ===================================================================== */
    /*                            STATE VARIABLES                            */
    /* ===================================================================== */
    // ───────────── Admin related state variables ─────────────
    /// @notice Standard decimal places for STRATO tokens
    /// @dev Default: 18 decimals for all STRATO tokens
    /// @dev Used for decimal conversion between external tokens and STRATO tokens
    uint256 public DECIMAL_PLACES = 18;

    /// @notice Circuit breaker for deposit operations
    /// @dev When true, all deposit operations are paused
    bool public depositsPaused;

    /// @notice Token factory contract for creating new STRATO tokens
    /// @dev Single source of truth for active token creation
    address public tokenFactory;

    /// @notice Lending registry contract for managing auto earning
    address public lendingRegistry;

    /// @notice MetalForge contract for auto-forging metals on deposit
    address public metalForge;

    /// @notice USDST token address for cross-chain minting/redeeming
    /// @dev Default USDST address: 0x937efa7e3a77e20bbdbd7c0d32b6514f368c1010
    address public USDST_ADDRESS = address(0x937efa7e3a77e20bbdbd7c0d32b6514f368c1010);

    /// @notice DirectMintPSM used to convert bridged stablecoins into USDST
    address public directMintPsm;

    /// @notice SaveUSDSTVault used for AUTO_SAVE deposits
    address public saveUsdstVault;

    /// @notice Circuit breaker for withdrawal operations
    /// @dev When true, all withdrawal operations are paused
    bool public withdrawalsPaused;

    /// @notice Time delay before users can abort stuck withdrawals
    /// @dev Default: 172800 seconds (48 hours)
    uint256 public WITHDRAWAL_ABORT_DELAY = 172800;

    /// @notice Threshold below which withdrawals bypass SAFE multi-sig and use hot wallet
    mapping (uint256 => mapping (address => uint256)) public hotWithdrawalThresholds;

    // ───────────── Deposit & withdrawal related state variables ─────────────
    /// @notice Registry of deposit transactions with replay protection
    /// @dev Maps external chain ID and transaction hash to deposit information
    /// @dev Key: (externalChainId, externalTxHash) -> Value: DepositInfo struct
    /// @dev Prevents duplicate processing of the same external transaction
    /// @dev Stores deposit state and conversion information
    mapping(uint256 => mapping(string => DepositInfo)) public record deposits;

    /// @notice Registry of post-deposit action requests
    /// @dev Key: (userAddress, externalChainId, externalTxHash) -> Value: DepositActionRequest
    mapping(address => mapping(uint256 => mapping(string => DepositActionRequest))) public record depositActionRequests;

    struct DepositActionIntent {
        uint256 action;
        address actionToken;
        uint256 minFinalOut;
    }

    struct DepositActionConfig {
        bool autoForge;
        bool autoSave;
    }

    /// @notice Deposit-keyed action intent recorded atomically by the relayer
    mapping(uint256 => mapping(string => DepositActionIntent)) public record depositActions;

    /// @notice Deposit key recorded for each source-router deposit id
    /// @dev Key: (externalChainId, depositRouter, depositId) -> deposit key. Routers number deposits
    ///      sequentially, so a gap in this table is a deposit that has not been recorded yet
    mapping(uint256 => mapping(address => mapping(uint256 => string))) public record depositKeysById;

    /// @notice Source-router deposit id for each deposit key recorded by recordDepositWindow
    mapping(uint256 => mapping(string => uint256)) public record depositIdsByKey;

    /// @notice External-token amount the relayer reported (after any rebase adjustment) for each
    ///         deposit recorded by recordDepositWindow; kept so a quarantined deposit can be resolved
    mapping(uint256 => mapping(string => uint256)) public record depositExternalAmounts;

    /// @notice Why recordDepositWindow quarantined a deposit; empty for deposits recorded normally
    mapping(uint256 => mapping(string => string)) public record depositQuarantineReasons;

    /// @notice Registry of withdrawal requests by withdrawal ID
    /// @dev Maps withdrawal ID to withdrawal information
    /// @dev Key: withdrawalId (uint256) -> Value: WithdrawalInfo struct
    mapping(uint256 => WithdrawalInfo) public record withdrawals;

    /// @notice Auto-incrementing counter for withdrawal IDs
    /// @dev Ensures unique withdrawal identifiers for each request
    uint256 public withdrawalCounter;

    /// @notice Triage wallet that received the escrow of a SWEPT withdrawal
    /// @dev Key: withdrawalId -> triage wallet. Set only by cancelAndSweepWithdrawal.
    mapping(uint256 => address) public record withdrawalSweptTo;

    // ───────────── Registry related state variables ─────────────
    /// @notice Registry of external chains and their configuration
    /// @dev Maps external chain ID to chain information including custody, router, and processing state
    /// @dev Key: externalChainId (uint256) -> Value: ChainInfo struct
    mapping(uint256 => ChainInfo) public record chains;

    /// @notice Registry of assets for each external chain
    /// @dev Maps external token address and chain ID to asset configuration
    /// @dev Key: (externalToken address, externalChainId) -> Value: AssetInfo struct
    /// @dev Used to configure token mappings between external chains and STRATO
    /// @dev Includes decimal conversion information for each token pair
    mapping(address => mapping(uint256 => AssetInfo)) public record assets;

    /// @notice Route allowlist for one-to-many external->STRATO mappings
    /// @dev Key: (externalToken, externalChainId, targetStratoToken) -> enabled
    mapping(address => mapping(uint256 => mapping(address => bool))) public record assetRouteEnabled;

    /// @notice Action allowlist for each external-to-STRATO route
    /// @dev Key: (externalToken, externalChainId, targetStratoToken) -> action flags
    mapping(address => mapping(uint256 => mapping(address => DepositActionConfig))) public record depositActionConfigs;

    /// @notice Tracks base tx hashes that were recorded via suffixed "<txHash>#<depositId>" window keys
    /// @dev Appended at end of state variables for proxy upgrade safety; prevents cross-entrypoint aliasing
    mapping(uint256 => mapping(string => bool)) public record suffixedDepositTxHashes;


    /* ===================================================================== */
    /*                            MODIFIERS                                  */
    /* ===================================================================== */
    /// @notice Ensures deposits are not paused
    /// @dev Prevents deposit operations when circuit breaker is active
    modifier whenDepositsOpen() {
        require(!depositsPaused, "MB: deposits paused");
        _;
    }

    /// @notice Ensures withdrawals are not paused
    /// @dev Prevents withdrawal operations when circuit breaker is active
    modifier whenWithdrawalsOpen() {
        require(!withdrawalsPaused, "MB: withdrawals paused");
        _;
    }

    /* ===================================================================== */
    /*                            FUNCTIONS                                  */
    /* ===================================================================== */
    // ───────────── Constructor related functions ─────────────
    /**
     * @dev Initializes the MercataBridge contract with the specified owner
     * @notice Sets up the bridge system with ownership and access control
     * @notice This is the main bridge contract that handles all cross-chain operations
     * @param _owner The address that will be set as the contract owner
     */
    constructor(
        address _owner
    ) Ownable(_owner) { }

    /**
     * @dev Initializes the bridge system with essential configuration
     * @notice Sets up token factory and default values for the bridge
     * @notice Must be called after deployment to configure the bridge properly
     * @notice Configures decimal places, USDST address, and withdrawal timeout
     * @param _tokenFactory The token factory contract address for creating STRATO tokens
     */
    function initialize(
        address _tokenFactory,
        address _lendingRegistry,
        address _metalForge
    ) external onlyOwner {
        DECIMAL_PLACES = 18;
        USDST_ADDRESS = address(0x937efa7e3a77e20bbdbd7c0d32b6514f368c1010);
        WITHDRAWAL_ABORT_DELAY = 172800;

        setTokenFactory(_tokenFactory);
        setLendingRegistry(_lendingRegistry);
        setMetalForge(_metalForge);
    }

    // ───────────── Admin related functions ─────────────
    /**
     * @dev Emergency function to set the last processed block for a chain
     * @notice Allows rollback of block processing state in emergency situations
     * @param externalChainId The external chain identifier
     * @param lastProcessedBlock The block number to set as last processed
     */
    function emergencySetLastProcessedBlock(
        uint256 externalChainId, uint256 lastProcessedBlock
    ) external onlyOwner {
        require(externalChainId > 0, "MB: invalid external chain id");
        ChainInfo chainInfo = chains[externalChainId];
        require(chainInfo.custody != address(0), "MB: chain missing");

        chainInfo.lastProcessedBlock = lastProcessedBlock;
        emit LastProcessedBlockUpdated(externalChainId, lastProcessedBlock);
        emit EmergencyBlockRollback(externalChainId, lastProcessedBlock);
    }

    /**
     * @dev Sets asset configuration for a specific external chain
     * @notice Maps external tokens to their STRATO equivalents with withdrawal limits
     * @notice Configures decimal conversion between external tokens and STRATO tokens
     * @param enabled Whether the asset is enabled for bridge operations
     * @param externalChainId The external chain identifier
     * @param externalDecimals The number of decimals for the external token (used for conversion)
     * @param externalName The name of the external token
     * @param externalSymbol The symbol of the external token
     * @param externalToken The address of the external token contract
     * @param maxPerWithdrawal Maximum amount per withdrawal (0 = unlimited)
     * @param stratoToken The corresponding STRATO token address
     */
    function setAsset(
        bool enabled, uint256 externalChainId, uint256 externalDecimals, string externalName, string externalSymbol, address externalToken, uint256 maxPerWithdrawal, address stratoToken
    ) external onlyOwner {
        require(chains[externalChainId].custody != address(0), "MB: chain missing");
        require(externalName.length > 0, "MB: invalid external name");
        require(externalSymbol.length > 0, "MB: invalid external symbol");
        require(stratoToken != address(0), "MB: invalid strato token");
        require(externalDecimals <= DECIMAL_PLACES, "MB: decimals exceed max");
        assets[externalToken][externalChainId] = AssetInfo(enabled, externalChainId, externalDecimals, externalName, externalSymbol, externalToken, maxPerWithdrawal, stratoToken);
        emit AssetUpdated(enabled, externalChainId, externalDecimals, externalName, externalSymbol, externalToken, maxPerWithdrawal, stratoToken);
    }

    /**
     * @dev Updates asset metadata (name and symbol) for an existing asset
     * @notice Only the owner can update asset metadata for existing assets
     * @notice Allows updating token display information without recreating the asset
     * @notice Validates that the asset exists before updating metadata
     * @param externalChainId The external chain identifier where the asset is configured
     * @param externalName The new name of the external token
     * @param externalSymbol The new symbol of the external token
     * @param externalToken The external token address to update
     */
    function setAssetMetadata(
        uint256 externalChainId, string externalName, string externalSymbol, address externalToken
    ) external onlyOwner {
        require(externalChainId > 0, "MB: invalid chain id");
        require(externalName.length > 0, "MB: invalid external name");
        require(externalSymbol.length > 0, "MB: invalid external symbol");
        require(chains[externalChainId].custody != address(0), "MB: chain missing");
        AssetInfo assetInfo = assets[externalToken][externalChainId];
        require(assetInfo.externalToken == externalToken, "MB: asset not found");
        assetInfo.externalName = externalName;
        assetInfo.externalSymbol = externalSymbol;
        emit AssetUpdated(assetInfo.enabled, externalChainId, assetInfo.externalDecimals, externalName, externalSymbol, externalToken, assetInfo.maxPerWithdrawal, assetInfo.stratoToken);
    }

    /**
     * @dev Sets token withdrawal limits for an existing asset
     * @notice Only the owner can set withdrawal limits for existing assets
     * @notice Allows configuring maximum withdrawal amounts for risk management
     * @notice Setting maxPerWithdrawal to 0 means unlimited withdrawals
     * @notice Validates that the asset exists before updating limits
     * @param externalChainId The external chain identifier where the asset is configured
     * @param externalToken The external token address to update limits for
     * @param maxPerWithdrawal Maximum amount per withdrawal (0 = unlimited)
     */
    function setWithdrawalLimits(
        uint256 externalChainId, address externalToken, uint256 maxPerWithdrawal
    ) external onlyOwner {
        require(externalChainId > 0, "MB: invalid chain id");
        require(chains[externalChainId].custody != address(0), "MB: chain missing");
        AssetInfo assetInfo = assets[externalToken][externalChainId];
        require(assetInfo.externalToken == externalToken, "MB: asset not found");
        assetInfo.maxPerWithdrawal = maxPerWithdrawal;
        emit AssetUpdated(assetInfo.enabled, externalChainId, assetInfo.externalDecimals, assetInfo.externalName, assetInfo.externalSymbol, externalToken, maxPerWithdrawal, assetInfo.stratoToken);
    }

    /**
     * @dev Sets chain configuration for bridge operations
     * @notice Configures external chain parameters including custody and router addresses
     * @param chainName The human-readable name of the external chain
     * @param custody The custody contract address on the external chain
     * @param enabled Whether the chain is enabled for bridge operations
     * @param externalChainId The unique identifier for the external chain
     * @param lastProcessedBlock The last processed block number for this chain
     * @param router The router contract address for deposits
     */
    function setChain(
        string chainName, address custody, address hotWallet, bool enabled, uint256 externalChainId, uint256 lastProcessedBlock, address router
    ) external onlyOwner {
        require(chainName.length > 0, "MB: invalid chain name");
        require(custody != address(0), "MB: zero custody address");
        require(externalChainId > 0, "MB: invalid external chain id");
        require(router != address(0), "MB: zero router address");
        chains[externalChainId] = ChainInfo(chainName, custody, hotWallet, router, enabled, lastProcessedBlock);
        emit ChainUpdated(chainName, custody, enabled, externalChainId, lastProcessedBlock, router, hotWallet);
    }

    /**
     * @dev Updates the last processed block for a specific chain
     * @notice Prevents rollback attacks by ensuring block numbers only increase
     * @param externalChainId The external chain identifier
     * @param lastProcessedBlock The new last processed block number
     */
    function setLastProcessedBlock(
        uint256 externalChainId, uint256 lastProcessedBlock
    ) external onlyOwner {
        require(externalChainId > 0, "MB: invalid external chain id");
        ChainInfo chainInfo = chains[externalChainId];
        require(chainInfo.custody != address(0), "MB: chain missing");

        require(lastProcessedBlock >= chainInfo.lastProcessedBlock, "MB: cannot rollback block");

        chainInfo.lastProcessedBlock = lastProcessedBlock;
        emit LastProcessedBlockUpdated(externalChainId, lastProcessedBlock);
    }

    /**
     * @dev Sets pause states for deposits and withdrawals
     * @notice Circuit breaker functionality to pause bridge operations
     * @param _deposits Whether to pause deposit operations
     * @param _withdrawals Whether to pause withdrawal operations
     */
    function setPause(bool _deposits, bool _withdrawals) external onlyOwner {
        depositsPaused    = _deposits;
        withdrawalsPaused = _withdrawals;
        emit PauseToggled(_deposits, _withdrawals);
    }

    /**
     * @dev Sets the token factory address
     * @notice Only the owner can update the token factory address
     * @param newFactory The new token factory address (must not be zero address)
     */
    function setTokenFactory(address newFactory) public onlyOwner {
        require(newFactory != address(0), "MB: zero");
        emit TokenFactoryUpdated(newFactory, tokenFactory);
        tokenFactory = newFactory;
    }

    /**
     * @dev Sets the lending registry address
     * @notice Only the owner can update the lending registry address
     * @param newLendingRegistry The new lending registry address (must not be zero address)
     */
    function setLendingRegistry(address newLendingRegistry) public onlyOwner {
        require(newLendingRegistry != address(0), "MB: zero lending registry address");
        emit LendingRegistryUpdated(newLendingRegistry, lendingRegistry);
        lendingRegistry = newLendingRegistry;
    }

    /**
     * @dev Sets the metal forge address
     * @notice Only the owner can update the metal forge address
     * @param newMetalForge The new metal forge address (must not be zero address)
     */
    function setMetalForge(address newMetalForge) public onlyOwner {
        require(newMetalForge != address(0), "MB: zero metal forge address");
        emit MetalForgeUpdated(newMetalForge, metalForge);
        metalForge = newMetalForge;
    }

    /**
     * @dev Sets the DirectMintPSM used by deposit actions
     * @notice The PSM must mint the bridge's configured USDST token
     */
    function setDirectMintPsm(address newDirectMintPsm) external onlyOwner {
        require(newDirectMintPsm != address(0), "MB: zero direct mint psm");
        require(DirectMintPSM(newDirectMintPsm).mintableToken() == USDST_ADDRESS, "MB: psm token mismatch");
        emit DirectMintPsmUpdated(newDirectMintPsm, directMintPsm);
        directMintPsm = newDirectMintPsm;
    }

    /**
     * @dev Sets the SaveUSDSTVault used by deposit actions
     * @notice The vault asset must be the bridge's configured USDST token
     */
    function setSaveUsdstVault(address newSaveUsdstVault) external onlyOwner {
        require(newSaveUsdstVault != address(0), "MB: zero save vault");
        require(SaveUSDSTVault(newSaveUsdstVault).asset() == USDST_ADDRESS, "MB: vault asset mismatch");
        emit SaveUsdstVaultUpdated(newSaveUsdstVault, saveUsdstVault);
        saveUsdstVault = newSaveUsdstVault;
    }

    /**
     * @dev Sets the USDST token address
     * @notice Only the owner can update the USDST address
     * @param newUSDSTAddress The new USDST token address (must not be zero address)
     */
    function setUSDSTAddress(address newUSDSTAddress) external onlyOwner {
        require(newUSDSTAddress != address(0), "MB: zero USDST address");
        emit USDSTAddressUpdated(newUSDSTAddress, USDST_ADDRESS);
        USDST_ADDRESS = newUSDSTAddress;
    }

    /**
     * @dev Toggles the enabled state of a chain
     * @notice Only the owner can enable/disable chains
     * @param externalChainId The external chain identifier
     * @param enabled Whether to enable or disable the chain
     */
    function toggleChain(uint256 externalChainId, bool enabled) external onlyOwner {
        require(externalChainId > 0, "MB: invalid chain id");
        require(chains[externalChainId].custody != address(0), "MB: chain not found");

        chains[externalChainId].enabled = enabled;
        emit ChainToggled(enabled, externalChainId);
    }

    /**
     * @dev Toggles the enabled state of an asset
     * @notice Only the owner can enable/disable assets
     * @param externalToken The external token address
     * @param externalChainId The external chain identifier
     * @param enabled Whether to enable or disable the asset
     */
    function toggleAsset(address externalToken, uint256 externalChainId, bool enabled) external onlyOwner {
        require(externalChainId > 0, "MB: invalid chain id");
        require(assets[externalToken][externalChainId].externalChainId == externalChainId, "MB: asset not found");

        assets[externalToken][externalChainId].enabled = enabled;
        emit AssetToggled(enabled, externalChainId, externalToken);
    }

    /**
     * @dev Enables/disables an external asset route to a target STRATO token
     * @notice Supports one-to-many mappings such as XAUT -> XAUTST and XAUT -> GOLDST
     * @param externalToken The external token address
     * @param externalChainId The external chain identifier
     * @param targetStratoToken The STRATO token that can be minted/burned for this route
     * @param enabled Whether route should be enabled
     */
    function setAssetRoute(
        address externalToken,
        uint256 externalChainId,
        address targetStratoToken,
        bool enabled
    ) external onlyOwner {
        require(externalChainId > 0, "MB: invalid chain id");
        require(targetStratoToken != address(0), "MB: invalid target token");
        require(assets[externalToken][externalChainId].externalChainId == externalChainId, "MB: asset not found");
        if (enabled) {
            require(TokenFactory(tokenFactory).isTokenActive(targetStratoToken), "MB: inactive token");
        }
        assetRouteEnabled[externalToken][externalChainId][targetStratoToken] = enabled;
    }

    function setDepositAction(
        address externalToken,
        uint256 externalChainId,
        address targetStratoToken,
        uint256 action,
        bool enabled
    ) external onlyOwner {
        require(
            action == uint256(DepositAction.AUTO_FORGE) ||
            action == uint256(DepositAction.AUTO_SAVE),
            "MB: invalid action"
        );
        if (enabled) {
            _requireRouteEnabled(externalToken, externalChainId, targetStratoToken);
        } else {
            require(targetStratoToken != address(0), "MB: invalid target token");
            require(assets[externalToken][externalChainId].stratoToken != address(0), "MB: asset missing");
        }
        DepositActionConfig config = depositActionConfigs[externalToken][externalChainId][targetStratoToken];
        if (action == uint256(DepositAction.AUTO_FORGE)) {
            config.autoForge = enabled;
        } else {
            config.autoSave = enabled;
        }
        emit DepositActionAvailabilityUpdated(externalToken, externalChainId, targetStratoToken, action, enabled);
    }

    /**
     * @dev Sets the hot withdrawal threshold
     * @notice Withdrawals with stratoTokenAmount below this threshold can bypass SAFE multi-sig
     * @notice Set to 0 to disable the hot wallet path (all withdrawals go through SAFE)
     * @param newThreshold The new threshold in wei (e.g. 100e18 for $100)
     */
    function setHotWithdrawalThreshold(uint256 chainId, address token, uint256 newThreshold) external onlyOwner {
        uint256 oldThreshold = hotWithdrawalThresholds[chainId][token];
        emit HotWithdrawalThresholdUpdated(chainId, token, newThreshold, oldThreshold);
        hotWithdrawalThresholds[chainId][token] = newThreshold;
    }

    // ───────────── Escrow related functions ─────────────
    /**
     * @dev Burns tokens from the escrow contract
     * @param token The token contract address
     * @param amount The amount of tokens to burn
     * @return actualAmount The actual amount of tokens burned
     */
    function _burnFunds(address token, uint256 amount) internal returns (uint256 actualAmount) {
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        AdminRegistry(Ownable(token).owner()).castVoteOnIssue(token, "burn", address(this), amount);
        actualAmount = balanceBefore - IERC20(token).balanceOf(address(this));
        require(actualAmount > 0, "MB: no tokens burned");
    }

    /**
     * @dev Escrows tokens from a user to this contract
     * @param token The token contract address
     * @param from The address to transfer tokens from
     * @param amount The amount of tokens to escrow
     * @return actualAmount The actual amount of tokens escrowed
     */
    function _escrowFunds(address token, address from, uint256 amount) internal returns (uint256 actualAmount) {
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        require(IERC20(token).transferFrom(from, address(this), amount), "MB: transfer failed");
        actualAmount = IERC20(token).balanceOf(address(this)) - balanceBefore;
        require(actualAmount > 0, "MB: no tokens received");
    }

    /**
     * @dev Mints tokens to a recipient address
     * @param token The token contract address
     * @param to The address to mint tokens to
     * @param amount The amount of tokens to mint
     * @return actualAmount The actual amount of tokens minted
     */
    function _mintFunds(address token, address to, uint256 amount) internal returns (uint256 actualAmount) {
        uint256 balanceBefore = IERC20(token).balanceOf(to);
        AdminRegistry(Ownable(token).owner()).castVoteOnIssue(token, "mint", to, amount);
        actualAmount = IERC20(token).balanceOf(to) - balanceBefore;
        require(actualAmount > 0, "MB: no tokens minted");
    }

    /**
     * @dev Refunds tokens from this contract to a recipient
     * @param token The token contract address
     * @param to The address to refund tokens to
     * @param amount The amount of tokens to refund
     * @return actualAmount The actual amount of tokens refunded
     */
    function _refundFunds(address token, address to, uint256 amount) internal returns (uint256 actualAmount) {
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        require(IERC20(token).transfer(to, amount), "MB: transfer failed");
        actualAmount = balanceBefore - IERC20(token).balanceOf(address(this));
        require(actualAmount > 0, "MB: no tokens sent");
    }

    function _isRouteEnabled(
        address externalToken,
        uint256 externalChainId,
        address targetStratoToken
    ) internal view returns (bool) {
        AssetInfo a = assets[externalToken][externalChainId];
        if (!a.enabled) return false;
        bool isDefaultRoute = targetStratoToken == a.stratoToken;
        bool isExplicitRoute = assetRouteEnabled[externalToken][externalChainId][targetStratoToken];
        return isDefaultRoute || isExplicitRoute;
    }

    function _requireRouteEnabled(
        address externalToken,
        uint256 externalChainId,
        address targetStratoToken
    ) internal view {
        require(targetStratoToken != address(0), "MB: invalid target token");
        require(assets[externalToken][externalChainId].stratoToken != address(0), "MB: asset missing");
        require(_isRouteEnabled(externalToken, externalChainId, targetStratoToken), "MB: route not enabled");
    }

    /// @dev Why a deposit cannot be minted as requested, or "" when it can
    function _depositQuarantineReason(
        uint256 externalChainId,
        address externalSender,
        address externalToken,
        uint256 externalTokenAmount,
        address stratoRecipient,
        address targetStratoToken
    ) internal returns (string) {
        if (externalSender == address(0)) return "invalid external sender";
        if (externalTokenAmount == 0) return "invalid external token amount";
        if (stratoRecipient == address(0)) return "invalid strato recipient";
        if (targetStratoToken == address(0)) return "invalid target token";
        if (assets[externalToken][externalChainId].stratoToken == address(0)) return "asset missing";
        if (!_isRouteEnabled(externalToken, externalChainId, targetStratoToken)) return "route not enabled";
        bool active = false;
        try {
            active = TokenFactory(tokenFactory).isTokenActive(targetStratoToken);
        } catch {
        }
        if (!active) return "inactive token";
        return "";
    }

    /// @dev Splits a deposit key "<txHash>#<depositId>" into its parts; a key without '#' carries no id
    function _splitDepositKey(string key) internal pure returns (string, bool, uint256) {
        bytes b = bytes(key);
        for (uint256 i = 0; i < b.length; i++) {
            if (b[i] == 0x23) {
                require(i > 0 && i + 1 < b.length, "MB: invalid deposit key");
                uint256 id = 0;
                for (uint256 j = i + 1; j < b.length; j++) {
                    require(b[j] >= 0x30 && b[j] <= 0x39, "MB: invalid deposit key");
                    id = id * 10 + (b[j] - 0x30);
                }
                require(id > 0, "MB: invalid deposit key");
                bytes hashPart = new bytes(i);
                for (uint256 k = 0; k < i; k++) {
                    hashPart[k] = b[k];
                }
                return (string(hashPart), true, id);
            }
        }
        return (key, false, 0);
    }

    /// @dev Canonical deposit key: the normalized source tx hash, followed by "#<depositId>" when
    ///      one source transaction emitted more than one deposit
    function _joinDepositKey(string hashPart, bool hasId, uint256 id) internal pure returns (string) {
        string normalized = hashPart.normalizeHex();
        if (!hasId) return normalized;
        return normalized + "#" + string(id);
    }

    function _normalizeDepositKey(string key) internal pure returns (string) {
        (string hashPart, bool hasId, uint256 id) = _splitDepositKey(key);
        return _joinDepositKey(hashPart, hasId, id);
    }

    /// @dev Canonical key for a deposit reported together with its router deposit id
    function _depositKey(string externalTxHash, uint256 depositId) internal pure returns (string) {
        (string hashPart, bool hasId, uint256 id) = _splitDepositKey(externalTxHash);
        require(!hasId || id == depositId, "MB: deposit key id mismatch");
        return _joinDepositKey(hashPart, hasId, id);
    }

    function _isDepositActionEnabled(
        DepositInfo d,
        uint256 externalChainId,
        uint256 action
    ) internal view returns (bool) {
        DepositActionConfig config = depositActionConfigs[d.externalToken][externalChainId][d.stratoToken];
        if (action == uint256(DepositAction.AUTO_FORGE)) return config.autoForge;
        if (action == uint256(DepositAction.AUTO_SAVE)) return config.autoSave;
        return false;
    }

    function _executeDepositAction(
        uint256 externalChainId,
        string normalizedTxHash
    ) internal {
        DepositInfo d = deposits[externalChainId][normalizedTxHash];
        DepositActionIntent intent = depositActions[externalChainId][normalizedTxHash];
        DepositAction action = DepositAction(intent.action);

        uint256 sourceAmount = _mintFunds(d.stratoToken, address(this), d.stratoTokenAmount);
        uint256 usdstOut;

        if (d.stratoToken == USDST_ADDRESS) {
            usdstOut = sourceAmount;
        } else {
            require(directMintPsm != address(0), "MB: direct mint psm not set");
            IERC20(d.stratoToken).approve(directMintPsm, sourceAmount);
            uint256 usdstBefore = IERC20(USDST_ADDRESS).balanceOf(address(this));
            DirectMintPSM(directMintPsm).mint(sourceAmount, d.stratoToken);
            usdstOut = IERC20(USDST_ADDRESS).balanceOf(address(this)) - usdstBefore;
            require(usdstOut > 0, "MB: no USDST minted");
        }

        if (action == DepositAction.AUTO_SAVE) {
            require(saveUsdstVault != address(0), "MB: save vault not set");
            IERC20(USDST_ADDRESS).approve(saveUsdstVault, usdstOut);
            uint256 sharesBefore = IERC20(saveUsdstVault).balanceOf(d.stratoRecipient);
            uint256 shares = SaveUSDSTVault(saveUsdstVault).deposit(usdstOut, d.stratoRecipient);
            uint256 actualShares = IERC20(saveUsdstVault).balanceOf(d.stratoRecipient) - sharesBefore;
            require(actualShares > 0 && actualShares == shares, "MB: autosave failed");
            require(actualShares >= intent.minFinalOut, "MB: autosave slippage");

            emit AutoSavedUSDST(
                externalChainId,
                normalizedTxHash,
                d.stratoRecipient,
                d.stratoToken,
                sourceAmount,
                usdstOut,
                saveUsdstVault,
                actualShares
            );
        } else {
            require(action == DepositAction.AUTO_FORGE, "MB: invalid action");
            require(metalForge != address(0), "MB: metal forge not set");
            require(intent.actionToken != address(0), "MB: invalid metal token");
            (bool metalEnabled,,) = MetalForge(metalForge).metalConfigs(intent.actionToken);
            require(metalEnabled, "MB: metal disabled");
            IERC20(USDST_ADDRESS).approve(metalForge, usdstOut);
            uint256 metalBefore = IERC20(intent.actionToken).balanceOf(address(this));
            MetalForge(metalForge).mintMetal(intent.actionToken, USDST_ADDRESS, usdstOut, intent.minFinalOut);
            uint256 metalOut = IERC20(intent.actionToken).balanceOf(address(this)) - metalBefore;
            require(metalOut > 0, "MB: no metal minted");
            require(IERC20(intent.actionToken).transfer(d.stratoRecipient, metalOut), "MB: metal transfer failed");

            emit AutoForgedViaPSM(
                externalChainId,
                normalizedTxHash,
                d.stratoRecipient,
                d.stratoToken,
                sourceAmount,
                usdstOut,
                intent.actionToken,
                metalOut
            );
        }
    }

    function _mintDepositFallback(
        DepositInfo d,
        uint256 externalChainId,
        string normalizedTxHash,
        DepositActionIntent intent
    ) internal {
        uint256 fallbackAmount = _mintFunds(d.stratoToken, d.stratoRecipient, d.stratoTokenAmount);
        emit DepositActionFallback(
            externalChainId,
            normalizedTxHash,
            d.stratoRecipient,
            intent.action,
            intent.actionToken,
            d.stratoToken,
            fallbackAmount
        );
    }

    function _deleteDepositAction(uint256 externalChainId, string normalizedTxHash) internal {
        delete depositActions[externalChainId][normalizedTxHash].action;
        delete depositActions[externalChainId][normalizedTxHash].actionToken;
        delete depositActions[externalChainId][normalizedTxHash].minFinalOut;
    }

    // ───────────── Deposit & withdrawal related functions ─────────────
    // ───────────── Deposit flow functions ─────────────
    /**
     * @dev Records a deposit transaction from an external chain
     * @notice Step-1 of the deposit flow - observes external transaction
     * @notice Creates deposit record but does NOT mint tokens yet
     * @notice Allows off-chain confirmation windows and fraud checks before step-2
     * @notice Converts external token amounts to STRATO token amounts using decimal conversion
     * @param externalChainId The external chain identifier where the deposit occurred
     * @param externalSender The address that sent the transaction on the external chain
     * @param externalToken The token address on the external chain
     * @param externalTokenAmount The amount of external tokens to deposit (in external token decimals)
     * @param externalTxHash The transaction hash on the external chain
     * @param stratoRecipient The STRATO address to receive the minted tokens
     * @param targetStratoToken The selected STRATO token route target
     */
    function deposit(
        uint256 externalChainId,
        address externalSender,
        address externalToken,
        uint256 externalTokenAmount,
        string externalTxHash,
        address stratoRecipient,
        address targetStratoToken
    ) public onlyOwner whenDepositsOpen {
        _recordDeposit(
            externalChainId,
            externalSender,
            externalToken,
            externalTokenAmount,
            externalTxHash,
            stratoRecipient,
            targetStratoToken
        );
    }

    function _recordDeposit(
        uint256 externalChainId,
        address externalSender,
        address externalToken,
        uint256 externalTokenAmount,
        string externalTxHash,
        address stratoRecipient,
        address targetStratoToken
    ) internal returns (string normalizedTxHash) {
        require(externalChainId > 0, "MB: invalid external chain id");
        require(externalSender != address(0), "MB: invalid external sender");
        require(externalTokenAmount > 0, "MB: invalid external token amount");
        require(externalTxHash.length > 0, "MB: invalid external tx hash");
        require(stratoRecipient != address(0), "MB: invalid strato recipient");
        require(chains[externalChainId].enabled, "MB: chain not enabled");

        // Normalize the transaction hash to prevent case-variation replay attacks
        // This is because SolidVm does not support bytes32
        normalizedTxHash = externalTxHash.normalizeHex();
        require(deposits[externalChainId][normalizedTxHash].bridgeStatus == BridgeStatus.NONE, "MB: duplicate deposit");
        require(!suffixedDepositTxHashes[externalChainId][normalizedTxHash], "MB: tx already recorded via window");

        AssetInfo a = assets[externalToken][externalChainId];
        _requireRouteEnabled(externalToken, externalChainId, targetStratoToken);
        require(TokenFactory(tokenFactory).isTokenActive(targetStratoToken), "MB: inactive token");

        // Example: 1e6 USDC * 10^(18-6) = 1e6 * 10^12 = 1e18 USDCST tokens
        uint256 stratoTokenAmount = externalTokenAmount * (10 ** (DECIMAL_PLACES - a.externalDecimals));
        require(stratoTokenAmount > 0, "MB: invalid strato token amount");

        deposits[externalChainId][normalizedTxHash] = DepositInfo(
            BridgeStatus.INITIATED, externalSender, externalToken, block.timestamp, stratoRecipient, targetStratoToken, stratoTokenAmount, block.timestamp
        );

        emit DepositInitiated(externalChainId, externalSender, normalizedTxHash, stratoRecipient, targetStratoToken, stratoTokenAmount);
    }

    function depositWithAction(
        uint256 externalChainId,
        address externalSender,
        address externalToken,
        uint256 externalTokenAmount,
        string externalTxHash,
        address stratoRecipient,
        address targetStratoToken,
        uint256 action,
        address actionToken,
        uint256 minFinalOut
    ) public onlyOwner whenDepositsOpen {
        string normalizedTxHash = _recordDeposit(
            externalChainId,
            externalSender,
            externalToken,
            externalTokenAmount,
            externalTxHash,
            stratoRecipient,
            targetStratoToken
        );
        if (action != 0) {
            depositActions[externalChainId][normalizedTxHash] = DepositActionIntent(
                action,
                actionToken,
                minFinalOut
            );
        }
    }

    /**
     * @dev Records multiple deposit transactions from external chains in a single call
     * @notice Batch version of deposit function for gas efficiency
     * @notice All arrays must have the same length and correspond by index
     * @notice Each deposit follows the same validation rules as individual deposit function
     * @notice Converts external token amounts to STRATO token amounts using decimal conversion
     * @param externalChainIds Array of external chain identifiers
     * @param externalSenders Array of external sender addresses
     * @param externalTokens Array of external token addresses
     * @param externalTokenAmounts Array of external token amounts (in external token decimals)
     * @param externalTxHashes Array of external transaction hashes
     * @param stratoRecipients Array of STRATO recipient addresses
     * @param targetStratoTokens Array of selected STRATO token route targets
     */
    function depositBatch(
        uint256[] externalChainIds,
        address[] externalSenders,
        address[] externalTokens,
        uint256[] externalTokenAmounts,
        string[] externalTxHashes,
        address[] stratoRecipients,
        address[] targetStratoTokens
    ) external onlyOwner whenDepositsOpen {
        uint256 n = externalChainIds.length;
        require(
            n > 0 &&
            n == externalSenders.length &&
            n == externalTokens.length &&
            n == externalTokenAmounts.length &&
            n == externalTxHashes.length &&
            n == stratoRecipients.length &&
            n == targetStratoTokens.length,
            "MB: len"
        );
        for (uint256 i = 0; i < n; i++) {
            _recordDeposit(
                externalChainIds[i],
                externalSenders[i],
                externalTokens[i],
                externalTokenAmounts[i],
                externalTxHashes[i],
                stratoRecipients[i],
                targetStratoTokens[i]
            );
        }
    }

    function depositBatchWithAction(
        uint256[] externalChainIds,
        address[] externalSenders,
        address[] externalTokens,
        uint256[] externalTokenAmounts,
        string[] externalTxHashes,
        address[] stratoRecipients,
        address[] targetStratoTokens,
        uint256[] actions,
        address[] actionTokens,
        uint256[] minFinalOuts
    ) external onlyOwner whenDepositsOpen {
        uint256 n = externalChainIds.length;
        require(
            n > 0 &&
            n == externalSenders.length &&
            n == externalTokens.length &&
            n == externalTokenAmounts.length &&
            n == externalTxHashes.length &&
            n == stratoRecipients.length &&
            n == targetStratoTokens.length &&
            n == actions.length &&
            n == actionTokens.length &&
            n == minFinalOuts.length,
            "MB: len"
        );
        for (uint256 i = 0; i < n; i++) {
            string normalizedTxHash = _recordDeposit(
                externalChainIds[i],
                externalSenders[i],
                externalTokens[i],
                externalTokenAmounts[i],
                externalTxHashes[i],
                stratoRecipients[i],
                targetStratoTokens[i]
            );
            if (actions[i] != 0) {
                depositActions[externalChainIds[i]][normalizedTxHash] = DepositActionIntent(
                    actions[i],
                    actionTokens[i],
                    minFinalOuts[i]
                );
            }
        }
    }

    /**
     * @dev Records every deposit the relayer found in one source-chain block window and advances
     *      that chain's lastProcessedBlock in the same transaction
     * @notice The checkpoint can never get ahead of the deposits it covers: both land together or not at all
     * @notice Idempotent: a deposit already recorded under the same router deposit id is skipped, and
     *         the checkpoint only moves forward, so replaying a window is safe
     * @notice A deposit that cannot be minted as requested (disabled route, unknown asset, inactive token,
     *         zero recipient) is recorded as QUARANTINED instead of reverting the whole window
     * @notice externalTxHashes[i] is the source transaction hash, or "<hash>#<depositId>" when that
     *         source transaction emitted more than one deposit
     * @param externalChainId The source chain of every deposit in the window
     * @param lastProcessedBlock The last source block the window covers; a value at or below the
     *        current checkpoint leaves it unchanged
     * @param depositIds Router deposit ids (DepositRouted.depositId)
     * @param actions Post-deposit action per deposit; 0 for a plain deposit
     */
    function recordDepositWindow(
        uint256 externalChainId,
        uint256 lastProcessedBlock,
        uint256[] depositIds,
        address[] externalSenders,
        address[] externalTokens,
        uint256[] externalTokenAmounts,
        string[] externalTxHashes,
        address[] stratoRecipients,
        address[] targetStratoTokens,
        uint256[] actions,
        address[] actionTokens,
        uint256[] minFinalOuts
    ) external onlyOwner whenDepositsOpen {
        require(externalChainId > 0, "MB: invalid external chain id");
        ChainInfo chainInfo = chains[externalChainId];
        require(chainInfo.enabled, "MB: chain not enabled");
        uint256 n = depositIds.length;
        require(
            n == externalSenders.length &&
            n == externalTokens.length &&
            n == externalTokenAmounts.length &&
            n == externalTxHashes.length &&
            n == stratoRecipients.length &&
            n == targetStratoTokens.length &&
            n == actions.length &&
            n == actionTokens.length &&
            n == minFinalOuts.length,
            "MB: len"
        );
        for (uint256 i = 0; i < n; i++) {
            _recordWindowDeposit(
                externalChainId,
                chainInfo.depositRouter,
                depositIds[i],
                externalSenders[i],
                externalTokens[i],
                externalTokenAmounts[i],
                externalTxHashes[i],
                stratoRecipients[i],
                targetStratoTokens[i],
                actions[i],
                actionTokens[i],
                minFinalOuts[i]
            );
        }
        if (lastProcessedBlock > chainInfo.lastProcessedBlock) {
            chainInfo.lastProcessedBlock = lastProcessedBlock;
            emit LastProcessedBlockUpdated(externalChainId, lastProcessedBlock);
        }
    }

    function _recordWindowDeposit(
        uint256 externalChainId,
        address depositRouter,
        uint256 depositId,
        address externalSender,
        address externalToken,
        uint256 externalTokenAmount,
        string externalTxHash,
        address stratoRecipient,
        address targetStratoToken,
        uint256 action,
        address actionToken,
        uint256 minFinalOut
    ) internal {
        require(depositId > 0, "MB: invalid deposit id");
        require(externalTxHash.length > 0, "MB: invalid external tx hash");
        (string hashPart, bool hasId, uint256 parsedId) = _splitDepositKey(externalTxHash);
        require(!hasId || parsedId == depositId, "MB: deposit key id mismatch");
        string baseHash = hashPart.normalizeHex();
        string key = _joinDepositKey(hashPart, hasId, parsedId);
        string keyForId = depositKeysById[externalChainId][depositRouter][depositId];

        if (deposits[externalChainId][key].bridgeStatus != BridgeStatus.NONE) {
            uint256 recordedId = depositIdsByKey[externalChainId][key];
            if (recordedId == 0) {
                // Recorded by an entry point that did not track ids: adopt the id this window reports
                require(bytes(keyForId).length == 0 || keyForId == key, "MB: deposit id reused");
                depositKeysById[externalChainId][depositRouter][depositId] = key;
                depositIdsByKey[externalChainId][key] = depositId;
                return;
            }
            require(recordedId == depositId, "MB: deposit id mismatch");
            return;
        }
        require(bytes(keyForId).length == 0, "MB: deposit id reused");
        if (hasId) {
            require(deposits[externalChainId][baseHash].bridgeStatus == BridgeStatus.NONE, "MB: base tx already recorded");
            suffixedDepositTxHashes[externalChainId][baseHash] = true;
        } else {
            require(!suffixedDepositTxHashes[externalChainId][baseHash], "MB: tx already recorded with deposit id");
        }

        depositKeysById[externalChainId][depositRouter][depositId] = key;
        depositIdsByKey[externalChainId][key] = depositId;
        depositExternalAmounts[externalChainId][key] = externalTokenAmount;

        AssetInfo a = assets[externalToken][externalChainId];
        uint256 stratoTokenAmount = 0;
        if (a.stratoToken != address(0)) {
            // Example: 1e6 USDC * 10^(18-6) = 1e18 USDCST tokens
            stratoTokenAmount = externalTokenAmount * (10 ** (DECIMAL_PLACES - a.externalDecimals));
        }

        string reason = _depositQuarantineReason(
            externalChainId,
            externalSender,
            externalToken,
            externalTokenAmount,
            stratoRecipient,
            targetStratoToken
        );
        if (reason.length == 0) {
            deposits[externalChainId][key] = DepositInfo(
                BridgeStatus.INITIATED, externalSender, externalToken, block.timestamp, stratoRecipient, targetStratoToken, stratoTokenAmount, block.timestamp
            );
            emit DepositInitiated(externalChainId, externalSender, key, stratoRecipient, targetStratoToken, stratoTokenAmount);
        } else {
            deposits[externalChainId][key] = DepositInfo(
                BridgeStatus.QUARANTINED, externalSender, externalToken, block.timestamp, stratoRecipient, targetStratoToken, stratoTokenAmount, block.timestamp
            );
            depositQuarantineReasons[externalChainId][key] = reason;
            emit DepositQuarantined(externalChainId, externalSender, key, stratoRecipient, targetStratoToken, externalTokenAmount, depositId, reason);
        }

        if (action != 0) {
            depositActions[externalChainId][key] = DepositActionIntent(action, actionToken, minFinalOut);
        }
    }

    /**
     * @dev Legacy lending-era action request retained for storage and ABI compatibility
     * @notice New confirmation logic intentionally ignores this sideband request
     * @param user The address requesting the action (must match the deposit recipient to be honored)
     * @param externalChainId The external chain identifier where the deposit occurred
     * @param externalTxHash The transaction hash on the external chain
     * @param action The legacy action type
     * @param targetToken Legacy action-specific target token
     */
    function requestDepositAction(address user, uint externalChainId, string externalTxHash, uint action, address targetToken) external onlyOwner {
        require(user != address(0), "MB: invalid user");
        require(externalChainId > 0, "MB: invalid external chain id");
        require(chains[externalChainId].enabled, "MB: chain not enabled");
        require(externalTxHash.length > 0, "MB: invalid external tx hash");
        require(action != uint(DepositAction.NONE), "MB: invalid action");
        DepositAction _action = DepositAction(action);

        string normalizedTxHash = _normalizeDepositKey(externalTxHash);

        require(deposits[externalChainId][normalizedTxHash].bridgeStatus != BridgeStatus.COMPLETED, "MB: Already completed");
        depositActionRequests[user][externalChainId][normalizedTxHash] = DepositActionRequest(_action, targetToken);

        emit DepositActionRequested(user, externalChainId, normalizedTxHash, _action, targetToken);
    }

    /**
     * @dev Confirms a deposit and mints wrapped tokens
     * @notice Step-2.1 of the deposit flow - verification passed, mint wrapped tokens
     * @notice Only deposits in INITIATED or PENDING_REVIEW status can be confirmed
     * @notice Delivers the requested action output or the source route token on fallback
     * @param externalChainId The external chain identifier where the deposit occurred
     * @param externalTxHash The transaction hash on the external chain
     */
    function confirmDeposit(
        uint256 externalChainId, string externalTxHash
    ) public onlyOwner whenDepositsOpen {
        require(externalChainId > 0, "MB: invalid external chain id");
        require(chains[externalChainId].enabled, "MB: chain not enabled");
        require(externalTxHash.length > 0, "MB: invalid external tx hash");

        // Normalize the transaction hash to prevent case-variation replay attacks
        // This is because SolidVm does not support bytes32
        string normalizedTxHash = _normalizeDepositKey(externalTxHash);
        DepositInfo d = deposits[externalChainId][normalizedTxHash];
        require(d.bridgeStatus == BridgeStatus.INITIATED || d.bridgeStatus == BridgeStatus.PENDING_REVIEW, "MB: bad state");

        DepositActionIntent intent = depositActions[externalChainId][normalizedTxHash];
        bool isExecutableAction = (
            intent.action == uint256(DepositAction.AUTO_FORGE) ||
            intent.action == uint256(DepositAction.AUTO_SAVE)
        ) && _isDepositActionEnabled(d, externalChainId, intent.action);
        if (isExecutableAction) {
            try {
                _executeDepositAction(externalChainId, normalizedTxHash);
            }
            catch {
                _mintDepositFallback(d, externalChainId, normalizedTxHash, intent);
            }
        }
        else if (intent.action != uint256(DepositAction.NONE)) {
            _mintDepositFallback(d, externalChainId, normalizedTxHash, intent);
        }
        else {
            uint256 actualMintedAmount = _mintFunds(d.stratoToken, d.stratoRecipient, d.stratoTokenAmount);
            require(actualMintedAmount > 0, "MB: no tokens minted");
        }

        _deleteDepositAction(externalChainId, normalizedTxHash);
        d.bridgeStatus = BridgeStatus.COMPLETED;
        d.timestamp = block.timestamp;
        emit DepositCompleted(externalChainId, d.externalSender, normalizedTxHash, d.stratoRecipient, d.stratoToken, d.stratoTokenAmount);
    }

    /**
     * @dev Confirms multiple deposits and mints wrapped tokens in a single call
     * @notice Batch version of confirmDeposit function for gas efficiency
     * @notice All arrays must have the same length and correspond by index
     * @notice Each deposit follows the same validation rules as individual confirmDeposit function
     * @param externalChainIds Array of external chain identifiers
     * @param externalTxHashes Array of external transaction hashes
     */
    function confirmDepositBatch(
        uint256[] externalChainIds, string[] externalTxHashes
    ) external onlyOwner whenDepositsOpen {
        uint256 n = externalChainIds.length;
        require(n > 0 && n == externalTxHashes.length, "MB: len");
        for (uint256 i = 0; i < n; i++) {
            confirmDeposit(externalChainIds[i], externalTxHashes[i]);
        }
    }

    /**
     * @dev Sets a deposit for manual review when verification fails
     * @notice Step-2.2 of the deposit flow - verification failed, set deposit for manual review
     * @notice Only deposits in INITIATED status can be set for review
     * @notice Owner can later abort or manually confirm reviewed deposits
     * @param externalChainId The external chain identifier where the deposit occurred
     * @param externalTxHash The transaction hash on the external chain
     */
    function reviewDeposit(
        uint256 externalChainId, string externalTxHash
    ) public onlyOwner whenDepositsOpen {
        require(externalChainId > 0, "MB: invalid external chain id");
        require(chains[externalChainId].enabled, "MB: chain not enabled");
        require(externalTxHash.length > 0, "MB: invalid external tx hash");

        // Normalize the transaction hash to prevent case-variation replay attacks
        // This is because SolidVm does not support bytes32
        string normalizedTxHash = _normalizeDepositKey(externalTxHash);
        DepositInfo d = deposits[externalChainId][normalizedTxHash];
        require(d.bridgeStatus == BridgeStatus.INITIATED, "MB: bad state");

        d.bridgeStatus = BridgeStatus.PENDING_REVIEW;
        d.timestamp = block.timestamp;

        emit DepositPendingReview(externalChainId, normalizedTxHash);
    }

    /**
     * @dev Sets multiple deposits for manual review when verification fails
     * @notice Batch version of reviewDeposit function for gas efficiency
     * @notice All arrays must have the same length and correspond by index
     * @notice Each deposit follows the same validation rules as individual reviewDeposit function
     * @param externalChainIds Array of external chain identifiers
     * @param externalTxHashes Array of external transaction hashes
     */
    function reviewDepositBatch(
        uint256[] externalChainIds, string[] externalTxHashes
    ) external onlyOwner whenDepositsOpen {
        uint256 n = externalChainIds.length;
        require(n > 0 && n == externalTxHashes.length, "MB: len");

        for (uint256 i = 0; i < n; i++) {
            reviewDeposit(externalChainIds[i], externalTxHashes[i]);
        }
    }

    /**
     * @dev Aborts a deposit that was marked for manual review or quarantined
     * @notice Step-2.3 of the deposit flow - cancel a deposit that was marked for review
     * @notice Only deposits in PENDING_REVIEW or QUARANTINED status can be aborted
     * @notice Only the owner can abort deposits, preventing token minting; any refund of the
     *         custodied funds happens on the external chain
     * @param externalChainId The external chain identifier where the deposit occurred
     * @param externalTxHash The transaction hash on the external chain
     */
    function abortDeposit(
        uint256 externalChainId, string externalTxHash
    ) public onlyOwner {
        require(externalChainId > 0, "MB: invalid external chain id");
        require(chains[externalChainId].enabled, "MB: chain not enabled");
        require(externalTxHash.length > 0, "MB: invalid external tx hash");

        // Normalize the transaction hash to prevent case-variation replay attacks
        // This is because SolidVm does not support bytes32
        string normalizedTxHash = _normalizeDepositKey(externalTxHash);
        DepositInfo d = deposits[externalChainId][normalizedTxHash];
        require(d.bridgeStatus == BridgeStatus.PENDING_REVIEW || d.bridgeStatus == BridgeStatus.QUARANTINED, "MB: bad state");

        d.bridgeStatus = BridgeStatus.ABORTED;
        d.timestamp = block.timestamp;

        _deleteDepositAction(externalChainId, normalizedTxHash);
        emit DepositAborted(externalChainId, normalizedTxHash);
    }

    /**
     * @dev Aborts multiple deposits that were marked for manual review
     * @notice Batch version of abortDeposit function for gas efficiency
     * @notice All arrays must have the same length and correspond by index
     * @notice Each deposit follows the same validation rules as individual abortDeposit function
     * @param externalChainIds Array of external chain identifiers
     * @param externalTxHashes Array of external transaction hashes
     */
    function abortDepositBatch(
        uint256[] externalChainIds, string[] externalTxHashes
    ) external onlyOwner {
        uint256 n = externalChainIds.length;
        require(n > 0 && n == externalTxHashes.length, "MB: len");

        for (uint256 i = 0; i < n; i++) {
            abortDeposit(externalChainIds[i], externalTxHashes[i]);
        }
    }

    /**
     * @dev Points a quarantined deposit at a STRATO token it can be minted as and returns it to INITIATED
     * @notice Governance resolution for a quarantined deposit, e.g. one that requested a retired route.
     *         Rerouting to the original token is how a deposit is released once its route is live again
     * @notice The relayer re-verifies the source transfer before confirming, so newStratoTokenAmount must
     *         equal what the source transfer converts to for the new token or the deposit returns to review
     * @param externalChainId The external chain identifier where the deposit occurred
     * @param externalTxHash The deposit key: the source tx hash, or "<hash>#<depositId>"
     * @param newTargetStratoToken The STRATO token to mint instead; its route must be enabled
     * @param newStratoTokenAmount The amount of newTargetStratoToken to mint
     */
    function rerouteDeposit(
        uint256 externalChainId, string externalTxHash, address newTargetStratoToken, uint256 newStratoTokenAmount
    ) external onlyOwner {
        require(externalChainId > 0, "MB: invalid external chain id");
        require(newStratoTokenAmount > 0, "MB: invalid strato token amount");
        string key = _normalizeDepositKey(externalTxHash);
        DepositInfo d = deposits[externalChainId][key];
        require(d.bridgeStatus == BridgeStatus.QUARANTINED, "MB: bad state");
        require(d.stratoRecipient != address(0), "MB: invalid strato recipient");
        _requireRouteEnabled(d.externalToken, externalChainId, newTargetStratoToken);
        require(TokenFactory(tokenFactory).isTokenActive(newTargetStratoToken), "MB: inactive token");

        emit DepositRerouted(externalChainId, key, d.stratoToken, newTargetStratoToken, d.stratoTokenAmount, newStratoTokenAmount);
        d.stratoToken = newTargetStratoToken;
        d.stratoTokenAmount = newStratoTokenAmount;
        d.bridgeStatus = BridgeStatus.INITIATED;
        d.timestamp = block.timestamp;
        depositQuarantineReasons[externalChainId][key] = "";
        _deleteDepositAction(externalChainId, key);
    }

    // ───────────── Withdrawal flow functions ─────────────
    /**
     * @dev Initiates a withdrawal request by escrowing tokens and creating a withdrawal record
     * @notice Step-1 of the withdrawal flow - user moves tokens into bridge escrow and creates request
     * @notice Returns deterministic withdrawal ID for indexers to enumerate without extra mappings
     * @notice Tokens are escrowed until the withdrawal is confirmed or aborted
     * @notice Converts STRATO token amounts to external token amounts using decimal conversion
     * @notice Any dust from decimal conversion rounding is kept by the user
     * @param externalChainId The external chain identifier where tokens should be sent
     * @param externalRecipient The address on the external chain to receive the tokens
     * @param externalToken The token address on the external chain
     * @param stratoToken The selected STRATO route token to escrow/burn
     * @param stratoTokenAmount The amount of STRATO tokens to withdraw (any dust from decimal conversion will be kept by user)
     * @return id The unique withdrawal identifier
     */
    function requestWithdrawal(
        uint256 externalChainId,
        address externalRecipient,
        address externalToken,
        address stratoToken,
        uint256 stratoTokenAmount
    ) external whenWithdrawalsOpen returns (uint256 id) {
        require(externalChainId > 0, "MB: invalid external chain id");
        require(externalRecipient != address(0), "MB: invalid external recipient");
        require(stratoToken != address(0), "MB: invalid strato token");
        require(stratoTokenAmount > 0, "MB: invalid strato token amount");
        require(chains[externalChainId].enabled, "MB: chain not enabled");

        AssetInfo a = assets[externalToken][externalChainId];
        _requireRouteEnabled(externalToken, externalChainId, stratoToken);
        require(TokenFactory(tokenFactory).isTokenActive(stratoToken), "MB: inactive token");

        // Example: 1e18 USDCST tokens / 10^(18-6) = 1e18 / 10^12 = 1e6 USDC
        // Round down to the nearest integer
        uint256 externalTokenAmount = stratoTokenAmount / (10 ** (DECIMAL_PLACES - a.externalDecimals));
        require(externalTokenAmount > 0, "MB: not enough external tokens");

        stratoTokenAmount = externalTokenAmount * (10 ** (DECIMAL_PLACES - a.externalDecimals));
        require(a.maxPerWithdrawal == 0 || stratoTokenAmount <= a.maxPerWithdrawal, "MB: per-withdrawal cap");
        stratoTokenAmount = _escrowFunds(stratoToken, msg.sender, stratoTokenAmount);
        require(stratoTokenAmount > 0, "MB: no tokens escrowed");

        // Example: 1e18 USDCST tokens / 10^(18-6) = 1e18 / 10^12 = 1e6 USDC
        // Round down to the nearest integer
        externalTokenAmount = stratoTokenAmount / (10 ** (DECIMAL_PLACES - a.externalDecimals));
        require(externalTokenAmount > 0, "MB: invalid external token amount");

        id = ++withdrawalCounter;

        uint256 hotThreshold = hotWithdrawalThresholds[externalChainId][externalToken];
        bool useHotWallet = stratoTokenAmount <= hotThreshold && chains[externalChainId].hotWallet != address(0);

        withdrawals[id] = WithdrawalInfo(
            BridgeStatus.INITIATED, "", externalChainId, externalRecipient, externalToken, externalTokenAmount, block.timestamp, msg.sender, stratoToken, stratoTokenAmount, block.timestamp, useHotWallet
        );

        emit WithdrawalRequested(externalRecipient, externalChainId, externalTokenAmount, stratoTokenAmount, stratoToken, msg.sender, id, useHotWallet);
    }

    /**
     * @dev Confirms a withdrawal request and sets it to pending review
     * @notice Step-2 of the withdrawal flow - custody transaction has been created but not executed
     * @notice Stores the custody transaction hash so UI can show approval progress
     * @notice Only withdrawals in INITIATED status can be confirmed
     * @param id The unique withdrawal identifier
     * @param custodyTxHash The custody transaction hash on the external chain
     */
    function confirmWithdrawal(
        uint256 id, string custodyTxHash
    ) public onlyOwner whenWithdrawalsOpen {
        require(id > 0, "MB: invalid withdrawal id");
        require(custodyTxHash.length > 0, "MB: invalid custody tx hash");

        WithdrawalInfo w = withdrawals[id];
        require(w.bridgeStatus == BridgeStatus.INITIATED, "MB: bad state");

        w.bridgeStatus = BridgeStatus.PENDING_REVIEW;
        w.timestamp = block.timestamp;

        // Normalize the custody tx hash to prevent case-variation replay attacks
        // This is because SolidVm does not support bytes32
        string normalizedCustodyTxHash = custodyTxHash.normalizeHex();
        w.custodyTxHash = normalizedCustodyTxHash;

        emit WithdrawalPending(normalizedCustodyTxHash, id);
    }

    /**
     * @dev Confirms multiple withdrawal requests and sets them to pending review
     * @notice Batch version of confirmWithdrawal function for gas efficiency
     * @notice All arrays must have the same length and correspond by index
     * @notice Each withdrawal follows the same validation rules as individual confirmWithdrawal function
     * @param ids Array of unique withdrawal identifiers
     * @param custodyTxHashes Array of custody transaction hashes on the external chain
     */
    function confirmWithdrawalBatch(
        uint256[] ids, string[] custodyTxHashes
    ) external onlyOwner whenWithdrawalsOpen {
        uint256 n = ids.length;
        require(n > 0 && n == custodyTxHashes.length, "MB: len");

        for (uint256 i = 0; i < n; i++) {
            confirmWithdrawal(ids[i], custodyTxHashes[i]);
        }
    }

    /**
     * @dev Finalizes a withdrawal by burning the escrowed tokens
     * @notice Step-3 of the withdrawal flow - custody transaction executed successfully, burn escrow
     * @notice Only withdrawals in PENDING_REVIEW status can be finalized
     * @notice Burns the corresponding STRATO tokens to complete the withdrawal
     * @param id The unique withdrawal identifier
     */
    function finaliseWithdrawal(
        uint256 id
    ) public onlyOwner whenWithdrawalsOpen {
        require(id > 0, "MB: invalid withdrawal id");

        WithdrawalInfo w = withdrawals[id];
        require(w.bridgeStatus == BridgeStatus.PENDING_REVIEW, "MB: bad state");

        uint256 actualBurnedAmount = _burnFunds(w.stratoToken, w.stratoTokenAmount);
        require(actualBurnedAmount > 0, "MB: no tokens burned");

        w.bridgeStatus = BridgeStatus.COMPLETED;
        w.timestamp = block.timestamp;

        emit WithdrawalCompleted(id, w.stratoSender, w.stratoToken, w.stratoTokenAmount);
    }

    /**
     * @dev Finalizes multiple withdrawals by burning the escrowed tokens
     * @notice Batch version of finaliseWithdrawal function for gas efficiency
     * @notice Each withdrawal follows the same validation rules as individual finaliseWithdrawal function
     * @param ids Array of unique withdrawal identifiers
     */
    function finaliseWithdrawalBatch(
        uint256[] ids
    ) external onlyOwner whenWithdrawalsOpen {
        uint256 n = ids.length;
        require(n > 0, "MB: len");

        for (uint256 i = 0; i < n; i++) {
            finaliseWithdrawal(ids[i]);
        }
    }

    /**
     * @dev Aborts a withdrawal and refunds the escrowed tokens
     * @notice Step-4 of the withdrawal flow - abort a withdrawal and refund tokens
     * @notice Admin can abort any withdrawal in INITIATED or PENDING_REVIEW status
     * @notice User can only abort their own withdrawal in INITIATED status after timeout
     * @notice Covers the scenario where admin disappears before confirming
     * @notice Does not cover the scenario where custody transaction is waiting to be signed
     * @param id The unique withdrawal identifier
     */
    function abortWithdrawal(
        uint256 id
    ) public {
        require(id > 0, "MB: invalid withdrawal id");

        WithdrawalInfo w = withdrawals[id];
        uint256 currentTimestamp = block.timestamp;
        address caller = msg.sender;

        bool isAuthorizedAbort = caller == owner();
        if (!isAuthorizedAbort) {
            try {
                isAuthorizedAbort = AdminRegistry(owner()).isWhitelisted(address(this), "abortWithdrawal", caller);
            } catch {
                isAuthorizedAbort = false;
            }
        }
        if (isAuthorizedAbort) {
            require(w.bridgeStatus == BridgeStatus.INITIATED || w.bridgeStatus == BridgeStatus.PENDING_REVIEW, "MB: not abortable");
        }
        else {
            require(!withdrawalsPaused, "MB: withdrawals paused");
            require(caller == w.stratoSender, "MB: not sender");
            require(w.bridgeStatus == BridgeStatus.INITIATED, "MB: not abortable");
            require(currentTimestamp >= w.requestedAt + WITHDRAWAL_ABORT_DELAY, "MB: wait 48h");
        }

        w.bridgeStatus = BridgeStatus.ABORTED;
        w.timestamp = currentTimestamp;

        uint256 actualRefundedAmount = _refundFunds(w.stratoToken, w.stratoSender, w.stratoTokenAmount);
        require(actualRefundedAmount > 0, "MB: no tokens refunded");

        emit WithdrawalAborted(id);
    }

    /**
     * @dev Aborts multiple withdrawals and refunds the escrowed tokens
     * @notice Batch version of abortWithdrawal function for gas efficiency
     * @notice Each withdrawal follows the same validation rules as individual abortWithdrawal function
     * @param ids Array of unique withdrawal identifiers
     */
    function abortWithdrawalBatch(
        uint256[] ids
    ) external {
        uint256 n = ids.length;
        require(n > 0, "MB: len");

        for (uint256 i = 0; i < n; i++) {
            abortWithdrawal(ids[i]);
        }
    }

    // ───────────── Incident response ─────────────
    /**
     * @dev Cancels a withdrawal request and moves its escrow to a triage wallet
     * @notice Incident-response tool: stops a theft from bridging out and captures the
     *         escrowed tokens so they can be returned to the victims. Governed by the
     *         AdminRegistry (the owner): every admin's vote must name the same id and
     *         the same triage wallet, which is the safeguard against a mistyped address.
     * @notice Allowed from INITIATED or PENDING_REVIEW. From PENDING_REVIEW a custody
     *         transaction has already been proposed on the external chain and MUST be
     *         rejected there as well, or the recipient is paid on both sides. The
     *         WithdrawalSwept event carries the custody tx hash for that purpose.
     * @notice Deliberately not gated by the withdrawal circuit breaker: an incident is
     *         when this runs, and withdrawals will usually be paused already.
     * @notice Moves the tokens with a plain transfer, exactly like abortWithdrawal. If
     *         the token itself has been paused, unpause it or whitelist the bridge for
     *         transfer on it first.
     * @notice Do NOT whitelist the relayer for this function: a relayer key compromise
     *         could then redirect every escrow in flight.
     * @param id The unique withdrawal identifier
     * @param triageWallet The address that receives the escrowed tokens
     */
    function cancelAndSweepWithdrawal(
        uint256 id, address triageWallet
    ) public onlyOwner {
        require(id > 0, "MB: invalid withdrawal id");
        require(triageWallet != address(0) && triageWallet != address(this), "MB: invalid triage wallet");

        WithdrawalInfo w = withdrawals[id];
        require(w.bridgeStatus == BridgeStatus.INITIATED || w.bridgeStatus == BridgeStatus.PENDING_REVIEW, "MB: not sweepable");

        w.bridgeStatus = BridgeStatus.SWEPT;
        w.timestamp = block.timestamp;
        withdrawalSweptTo[id] = triageWallet;

        uint256 actualSweptAmount = _refundFunds(w.stratoToken, triageWallet, w.stratoTokenAmount);
        require(actualSweptAmount > 0, "MB: no tokens swept");

        emit WithdrawalSwept(id, w.stratoSender, w.stratoToken, w.stratoTokenAmount, triageWallet, w.custodyTxHash);
    }

    /**
     * @dev Cancels multiple withdrawals and moves their escrow to one triage wallet
     * @notice Batch version of cancelAndSweepWithdrawal; each id follows the same rules,
     *         and one bad id makes the whole batch revert
     * @param ids Array of unique withdrawal identifiers
     * @param triageWallet The address that receives all of the escrowed tokens
     */
    function cancelAndSweepWithdrawalBatch(
        uint256[] ids, address triageWallet
    ) external onlyOwner {
        uint256 n = ids.length;
        require(n > 0, "MB: len");

        for (uint256 i = 0; i < n; i++) {
            cancelAndSweepWithdrawal(ids[i], triageWallet);
        }
    }
}
