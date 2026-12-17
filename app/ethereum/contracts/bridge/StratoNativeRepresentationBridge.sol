// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

import "./StratoNativeRepresentationToken.sol";

/// @title StratoNativeRepresentationBridge
/// @notice Controls minting of external representation tokens and user-initiated redemption requests.
/// @notice Redemption is safe because the bridge first receives representation tokens from the user,
///         then burns only the tokens held by this contract, and finally emits a canonical event for relayers.
contract StratoNativeRepresentationBridge is
    Initializable,
    AccessControlUpgradeable,
    ReentrancyGuardUpgradeable,
    PausableUpgradeable,
    EIP712Upgradeable,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;
    using ECDSA for bytes32;

    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    bytes32 public constant MAPPING_ADMIN_ROLE = keccak256("MAPPING_ADMIN_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant UNPAUSER_ROLE = keccak256("UNPAUSER_ROLE");
    bytes32 public constant ATTESTATION_ADMIN_ROLE = keccak256("ATTESTATION_ADMIN_ROLE");
    bytes32 public constant MINT_CANCELLER_ROLE = keccak256("MINT_CANCELLER_ROLE");
    // Grant to the dedicated instant executor; manual mints require the custody Safe.
    bytes32 public constant MINT_EXECUTOR_ROLE = keccak256("MINT_EXECUTOR_ROLE");
    bytes32 public constant REFUND_APPROVER_ROLE = keccak256("REFUND_APPROVER_ROLE");
    bytes32 private constant NATIVE_MINT_ATTESTATION_V2_TYPEHASH = keccak256(
        "NativeMintAttestationV2(uint256 sourceChainId,address sourceBridge,uint256 destinationChainId,address destinationBridge,uint256 sourceWithdrawalId,address stratoToken,address representationToken,address recipient,uint256 amount,uint256 notBefore,uint256 deadline,bool useInstantPath,uint256 signerSetVersion)"
    );

    struct NativeMintAttestationV2 {
        uint256 sourceChainId;
        address sourceBridge;
        uint256 destinationChainId;
        address destinationBridge;
        uint256 sourceWithdrawalId;
        address stratoToken;
        address representationToken;
        address recipient;
        uint256 amount;
        uint256 notBefore;
        uint256 deadline;
        bool useInstantPath;
        uint256 signerSetVersion;
    }

    mapping(address => address) public stratoToRepresentation;
    mapping(address => address) public representationToStrato;
    mapping(address => bool) public routeActive;
    mapping(address => bool) public routeFrozen;
    mapping(bytes32 => bool) public processedMints;
    mapping(address => bool) public attestationSigners;

    uint96 public redemptionId;
    uint8 public attestationThreshold;
    uint8 public attestationSignerCount;
    uint256 public maxAttestationValiditySeconds;
    bool public mintsPaused;
    bool public redemptionsPaused;
    mapping(uint256 => bool) public refundedRedemptions;
    mapping(bytes32 => bool) public canceledMints;
    uint256 public signerSetVersion;

    struct MintPolicy {
        uint256 capacity;
        uint256 refillRate;
        uint256 consumed;
        uint256 lastRefillAt;
    }
    // Rate limit on representation supply created by mints and redemption refunds.
    mapping(address => MintPolicy) public mintPolicies;
    mapping(uint256 => bytes32) public redemptionCommitments;
    mapping(bytes32 => uint256) public redemptionRefundApprovalDeadline;
    uint256 public constant MAX_INSTANT_ATTESTATION_VALIDITY_SECONDS = 30 minutes;
    // STRATO bridges whose attestations this bridge accepts, by source chain.
    mapping(uint256 => mapping(address => bool)) public sourceBridges;
    // Smallest redemption a representation token accepts. Zero means no minimum.
    mapping(address => uint256) public minRedemptionAmount;

    event MintPolicyUpdated(address indexed representationToken, uint256 capacity, uint256 refillRate);

    function setMintPolicy(
        address representationToken,
        uint256 capacity,
        uint256 refillRate
    ) external onlyRole(MAPPING_ADMIN_ROLE) {
        if (representationToken == address(0)) revert InvalidAddress();
        if (capacity == 0 || refillRate == 0 || refillRate > capacity) revert InvalidMintPolicy();
        MintPolicy storage policy = mintPolicies[representationToken];
        _refillMintBucket(policy);
        policy.capacity = capacity;
        policy.refillRate = refillRate;
        emit MintPolicyUpdated(representationToken, capacity, refillRate);
    }

    function _refillMintBucket(MintPolicy storage policy) internal {
        if (policy.refillRate != 0) {
            uint256 elapsed = block.timestamp - policy.lastRefillAt;
            policy.consumed = elapsed > policy.consumed / policy.refillRate
                ? 0 : policy.consumed - elapsed * policy.refillRate;
        }
        policy.lastRefillAt = block.timestamp;
    }

    function _consumeMintCapacity(address representationToken, uint256 amount) internal {
        MintPolicy storage policy = mintPolicies[representationToken];
        _refillMintBucket(policy);
        if (policy.consumed > policy.capacity || amount > policy.capacity - policy.consumed) {
            revert MintLimitExceeded();
        }
        policy.consumed += amount;
    }

    event NativeMintCanceled(bytes32 indexed mintId, uint256 sourceChainId, address sourceBridge, uint256 sourceWithdrawalId);

    function cancelMint(uint256 sourceChainId, address sourceBridge, uint256 sourceWithdrawalId) external onlyRole(MINT_CANCELLER_ROLE) {
        if (sourceChainId == 0 || sourceBridge == address(0) || sourceWithdrawalId == 0) revert InvalidAttestation();
        bytes32 mintId = keccak256(abi.encode(sourceChainId, sourceBridge, sourceWithdrawalId));
        if (processedMints[mintId]) revert DuplicateMint();
        canceledMints[mintId] = true;
        emit NativeMintCanceled(mintId, sourceChainId, sourceBridge, sourceWithdrawalId);
    }

    struct RedemptionRefund {
        uint256 sourceChainId;
        address sourceBridge;
        uint256 destinationChainId;
        address destinationBridge;
        uint256 redemptionId;
        address representationToken;
        address recipient;
        uint256 amount;
        uint256 deadline;
        uint256 signerSetVersion;
    }
    bytes32 private constant REDEMPTION_REFUND_TYPEHASH = keccak256(
        "RedemptionRefund(uint256 sourceChainId,address sourceBridge,uint256 destinationChainId,address destinationBridge,uint256 redemptionId,address representationToken,address recipient,uint256 amount,uint256 deadline,uint256 signerSetVersion)"
    );
    bytes32 private constant REDEMPTION_REFUND_REVIEW_TYPEHASH = keccak256(
        "RedemptionRefundReview(uint256 sourceChainId,address sourceBridge,uint256 destinationChainId,address destinationBridge,uint256 redemptionId,address representationToken,address recipient,uint256 amount)"
    );
    event RedemptionRefunded(uint256 indexed redemptionId, address indexed representationToken, address indexed recipient, uint256 amount);
    event RedemptionRefundApproved(bytes32 indexed reviewDigest, uint256 approvalDeadline);
    event RedemptionRefundApprovalRevoked(bytes32 indexed reviewDigest);

    function redemptionCommitment(
        address representationToken,
        address recipient,
        uint256 amount
    ) public pure returns (bytes32) {
        return keccak256(abi.encode(representationToken, recipient, amount));
    }

    function redemptionRefundReviewDigest(
        RedemptionRefund calldata a
    ) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(
            REDEMPTION_REFUND_REVIEW_TYPEHASH,
            a.sourceChainId,
            a.sourceBridge,
            a.destinationChainId,
            a.destinationBridge,
            a.redemptionId,
            a.representationToken,
            a.recipient,
            a.amount
        )));
    }

    function approveRedemptionRefund(
        bytes32 reviewDigest,
        uint256 approvalDeadline
    ) external onlyRole(REFUND_APPROVER_ROLE) {
        if (reviewDigest == bytes32(0) || approvalDeadline < block.timestamp) {
            revert InvalidAttestation();
        }
        redemptionRefundApprovalDeadline[reviewDigest] = approvalDeadline;
        emit RedemptionRefundApproved(reviewDigest, approvalDeadline);
    }

    function revokeRedemptionRefundApproval(
        bytes32 reviewDigest
    ) external onlyRole(REFUND_APPROVER_ROLE) {
        delete redemptionRefundApprovalDeadline[reviewDigest];
        emit RedemptionRefundApprovalRevoked(reviewDigest);
    }

    function refundRedemption(RedemptionRefund calldata a, bytes[] calldata signatures)
        external onlyRole(MINT_EXECUTOR_ROLE) whenNotPaused whenMintsNotPaused nonReentrant {
        if (a.sourceChainId == 0 || a.sourceBridge == address(0) || a.destinationChainId != block.chainid ||
            a.destinationBridge != address(this) || a.redemptionId == 0 || a.redemptionId > redemptionId ||
            a.representationToken == address(0) || a.recipient == address(0) || a.amount == 0) revert InvalidAttestation();
        if (
            redemptionCommitments[a.redemptionId] !=
                redemptionCommitment(a.representationToken, a.recipient, a.amount)
        ) revert InvalidRedemptionCommitment();
        if (!sourceBridges[a.sourceChainId][a.sourceBridge]) revert SourceBridgeDisabled();
        if (a.deadline < block.timestamp) revert AttestationExpired();
        if (a.deadline > block.timestamp + maxAttestationValiditySeconds) revert InvalidAttestation();
        if (a.signerSetVersion != signerSetVersion) revert InvalidAttestation();
        if (refundedRedemptions[a.redemptionId]) revert DuplicateMint();
        _verifyAttestationSignatures(_hashTypedDataV4(keccak256(abi.encode(REDEMPTION_REFUND_TYPEHASH, a))), signatures);
        bytes32 reviewDigest = redemptionRefundReviewDigest(a);
        if (redemptionRefundApprovalDeadline[reviewDigest] < a.deadline) {
            revert RedemptionRefundApprovalRequired();
        }
        delete redemptionRefundApprovalDeadline[reviewDigest];
        refundedRedemptions[a.redemptionId] = true;
        _consumeMintCapacity(a.representationToken, a.amount);
        StratoNativeRepresentationToken(a.representationToken).mint(a.recipient, a.amount);
        emit RedemptionRefunded(a.redemptionId, a.representationToken, a.recipient, a.amount);
    }

    event RepresentationMinted(
        uint256 sourceChainId,
        address indexed sourceBridge,
        uint256 indexed sourceWithdrawalId,
        address indexed stratoToken,
        address representationToken,
        address recipient,
        uint256 amount,
        bytes32 mintId
    );
    event RedemptionRequested(
        address indexed representationToken,
        uint256 amount,
        address indexed sender,
        address indexed stratoRecipient,
        uint96 redemptionId
    );
    event RedemptionRequestedWithRoute(
        address indexed representationToken,
        uint256 amount,
        address indexed sender,
        address indexed stratoRecipient,
        uint96 redemptionId,
        address actionToken,
        uint256 minFinalOut
    );

    event TokenMappingRegistered(
        address indexed stratoToken,
        address indexed representationToken,
        bool frozen
    );
    event TokenMappingDisabled(
        address indexed stratoToken,
        address indexed representationToken
    );
    event TokenMappingEnabled(
        address indexed stratoToken,
        address indexed representationToken
    );
    event TokenMappingFrozen(
        address indexed stratoToken,
        address indexed representationToken
    );
    event TokenMappingMigrated(
        address indexed stratoToken,
        address indexed previousRepresentationToken,
        address indexed newRepresentationToken,
        bool frozen
    );
    event MintPauseUpdated(bool paused);
    event RedemptionPauseUpdated(bool paused);
    event AttestationSignerUpdated(address indexed signer, bool enabled);
    event AttestationThresholdUpdated(uint8 threshold);
    event MaxAttestationValidityUpdated(uint256 previousValiditySeconds, uint256 newValiditySeconds);
    event SourceBridgeUpdated(uint256 indexed sourceChainId, address indexed sourceBridge, bool enabled);
    event MinRedemptionAmountUpdated(address indexed representationToken, uint256 minAmount);

    error InvalidAddress();
    error ZeroAmount();
    error InvalidAttestation();
    error InvalidAttestationThreshold();
    error AttestationNotReady();
    error AttestationExpired();
    error BadAttestationSignatures();
    error TokenNotMapped();
    error RouteDisabled();
    error RouteFrozen();
    error ExistingTokenMapping();
    error RepresentationAlreadyMapped();
    error DuplicateMint();
    error InvalidRedemptionCommitment();
    error RedemptionRefundApprovalRequired();
    error MintsPaused();
    error RedemptionsPaused();
    error RouteHasSupply();
    error InvalidMintPolicy();
    error MintLimitExceeded();
    error SourceBridgeDisabled();
    error BelowMinimumRedemption();

    modifier whenMintsNotPaused() {
        if (mintsPaused) revert MintsPaused();
        _;
    }

    modifier whenRedemptionsNotPaused() {
        if (redemptionsPaused) revert RedemptionsPaused();
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address admin) external initializer {
        if (admin == address(0)) revert InvalidAddress();

        __AccessControl_init();
        __ReentrancyGuard_init();
        __Pausable_init();
        __EIP712_init("StratoNativeRepresentationBridge", "1");
        __UUPSUpgradeable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);
        _grantRole(MAPPING_ADMIN_ROLE, admin);
        _grantRole(PAUSER_ROLE, admin);
        _grantRole(UNPAUSER_ROLE, admin);
        _grantRole(ATTESTATION_ADMIN_ROLE, admin);
        _grantRole(MINT_EXECUTOR_ROLE, admin);
        _grantRole(MINT_CANCELLER_ROLE, admin);
        _grantRole(REFUND_APPROVER_ROLE, admin);
        maxAttestationValiditySeconds = 7 days;
    }

    function mintRepresentationWithAttestationV2(
        NativeMintAttestationV2 calldata attestation,
        bytes[] calldata signatures
    ) external whenNotPaused whenMintsNotPaused nonReentrant {
        _checkRole(
            attestation.useInstantPath
                ? MINT_EXECUTOR_ROLE
                : DEFAULT_ADMIN_ROLE
        );
        _verifyAttestationSignatures(attestationDigestV2(attestation), signatures);
        _settleMint(attestation);
    }

    function _settleMint(NativeMintAttestationV2 memory attestation) internal {
        bytes32 mintId = _validateMintAttestation(attestation);

        if (processedMints[mintId] || canceledMints[mintId]) revert DuplicateMint();
        processedMints[mintId] = true;
        _consumeMintCapacity(attestation.representationToken, attestation.amount);

        StratoNativeRepresentationToken(attestation.representationToken).mint(
            attestation.recipient,
            attestation.amount
        );

        emit RepresentationMinted(
            attestation.sourceChainId,
            attestation.sourceBridge,
            attestation.sourceWithdrawalId,
            attestation.stratoToken,
            attestation.representationToken,
            attestation.recipient,
            attestation.amount,
            mintId
        );
    }

    function _validateMintAttestation(
        NativeMintAttestationV2 memory attestation
    ) internal view returns (bytes32 mintId) {
        if (attestation.sourceChainId == 0) revert InvalidAttestation();
        if (attestation.sourceBridge == address(0)) revert InvalidAttestation();
        if (attestation.sourceWithdrawalId == 0) revert InvalidAttestation();
        if (!sourceBridges[attestation.sourceChainId][attestation.sourceBridge]) revert SourceBridgeDisabled();
        if (attestation.destinationChainId != block.chainid) revert InvalidAttestation();
        if (attestation.destinationBridge != address(this)) revert InvalidAttestation();
        if (attestation.recipient == address(0)) revert InvalidAddress();
        if (attestation.amount == 0) revert ZeroAmount();
        if (attestation.notBefore > block.timestamp) revert AttestationNotReady();
        if (attestation.deadline < block.timestamp) revert AttestationExpired();
        if (attestation.deadline < attestation.notBefore) revert InvalidAttestation();
        if (attestation.signerSetVersion != signerSetVersion) revert InvalidAttestation();
        uint256 maxValiditySeconds = attestation.useInstantPath &&
            maxAttestationValiditySeconds > MAX_INSTANT_ATTESTATION_VALIDITY_SECONDS
            ? MAX_INSTANT_ATTESTATION_VALIDITY_SECONDS
            : maxAttestationValiditySeconds;
        if (attestation.deadline > attestation.notBefore + maxValiditySeconds) {
            revert InvalidAttestation();
        }
        address representationToken = stratoToRepresentation[attestation.stratoToken];
        if (representationToken == address(0)) revert TokenNotMapped();
        if (representationToken != attestation.representationToken) revert InvalidAttestation();
        if (!routeActive[attestation.stratoToken]) revert RouteDisabled();

        mintId = keccak256(abi.encode(
            attestation.sourceChainId,
            attestation.sourceBridge,
            attestation.sourceWithdrawalId
        ));
    }

    function _verifyAttestationSignatures(
        bytes32 digest,
        bytes[] calldata signatures
    ) internal view {
        uint8 threshold = attestationThreshold;
        if (threshold < 2 || signatures.length < threshold) {
            revert InvalidAttestationThreshold();
        }

        address previousSigner = address(0);
        uint8 validSignatures = 0;
        for (uint256 i = 0; i < signatures.length; i++) {
            address signer = digest.recover(signatures[i]);
            if (!attestationSigners[signer] || signer <= previousSigner) {
                revert BadAttestationSignatures();
            }
            previousSigner = signer;
            unchecked {
                ++validSignatures;
            }
        }

        if (validSignatures < threshold) revert BadAttestationSignatures();
    }

    function requestRedemption(
        address representationToken,
        uint256 amount,
        address stratoRecipient
    ) external whenNotPaused whenRedemptionsNotPaused nonReentrant {
        _burnForRedemption(representationToken, amount, stratoRecipient);
        emit RedemptionRequested(representationToken, amount, msg.sender, stratoRecipient, redemptionId);
    }

    function requestRedemptionWithRoute(
        address representationToken,
        uint256 amount,
        address stratoRecipient,
        address actionToken,
        uint256 minFinalOut
    ) external whenNotPaused whenRedemptionsNotPaused nonReentrant {
        if (actionToken == address(0)) revert InvalidAddress();
        if (minFinalOut == 0) revert ZeroAmount();
        _burnForRedemption(representationToken, amount, stratoRecipient);
        emit RedemptionRequestedWithRoute(
            representationToken, amount, msg.sender, stratoRecipient,
            redemptionId, actionToken, minFinalOut
        );
    }

    function _burnForRedemption(address representationToken, uint256 amount, address stratoRecipient) internal {
        if (representationToken == address(0)) revert InvalidAddress();
        if (stratoRecipient == address(0)) revert InvalidAddress();
        if (amount == 0) revert ZeroAmount();
        if (amount < minRedemptionAmount[representationToken]) revert BelowMinimumRedemption();
        address stratoToken = representationToStrato[representationToken];
        if (stratoToken == address(0)) revert TokenNotMapped();
        if (!routeActive[stratoToken]) revert RouteDisabled();

        IERC20(representationToken).safeTransferFrom(msg.sender, address(this), amount);
        StratoNativeRepresentationToken(representationToken).burn(amount);
        ++redemptionId;
        redemptionCommitments[redemptionId] =
            redemptionCommitment(representationToken, msg.sender, amount);
    }

    function attestationDigestV2(
        NativeMintAttestationV2 calldata attestation
    ) public view returns (bytes32) {
        // Encoded in two halves and concatenated. Every field is a value
        // type, so abi.encode is plain 32-byte-word concatenation and the
        // result is byte-identical to encoding all fields at once -- which
        // does not fit in one stack frame.
        return _hashTypedDataV4(
            keccak256(
                bytes.concat(
                    abi.encode(
                        NATIVE_MINT_ATTESTATION_V2_TYPEHASH,
                        attestation.sourceChainId,
                        attestation.sourceBridge,
                        attestation.destinationChainId,
                        attestation.destinationBridge,
                        attestation.sourceWithdrawalId,
                        attestation.stratoToken,
                        attestation.representationToken
                    ),
                    abi.encode(
                        attestation.recipient,
                        attestation.amount,
                        attestation.notBefore,
                        attestation.deadline,
                        attestation.useInstantPath,
                        attestation.signerSetVersion
                    )
                )
            )
        );
    }

    function registerTokenMapping(
        address stratoToken,
        address representationToken,
        bool freezeRoute
    ) public onlyRole(MAPPING_ADMIN_ROLE) {
        if (stratoToken == address(0) || representationToken == address(0)) revert InvalidAddress();
        if (stratoToRepresentation[stratoToken] != address(0)) revert ExistingTokenMapping();
        if (representationToStrato[representationToken] != address(0)) revert RepresentationAlreadyMapped();

        stratoToRepresentation[stratoToken] = representationToken;
        representationToStrato[representationToken] = stratoToken;
        routeActive[stratoToken] = true;
        routeFrozen[stratoToken] = freezeRoute;

        emit TokenMappingRegistered(stratoToken, representationToken, freezeRoute);
    }

    function setTokenMapping(
        address stratoToken,
        address representationToken
    ) external onlyRole(MAPPING_ADMIN_ROLE) {
        registerTokenMapping(stratoToken, representationToken, false);
    }

    function disableTokenMapping(address stratoToken) external onlyRole(MAPPING_ADMIN_ROLE) {
        address representationToken = stratoToRepresentation[stratoToken];
        if (representationToken == address(0)) revert TokenNotMapped();
        routeActive[stratoToken] = false;
        emit TokenMappingDisabled(stratoToken, representationToken);
    }

    function enableTokenMapping(address stratoToken) external onlyRole(MAPPING_ADMIN_ROLE) {
        address representationToken = stratoToRepresentation[stratoToken];
        if (representationToken == address(0)) revert TokenNotMapped();
        routeActive[stratoToken] = true;
        emit TokenMappingEnabled(stratoToken, representationToken);
    }

    function freezeTokenMapping(address stratoToken) external onlyRole(MAPPING_ADMIN_ROLE) {
        address representationToken = stratoToRepresentation[stratoToken];
        if (representationToken == address(0)) revert TokenNotMapped();
        routeFrozen[stratoToken] = true;
        emit TokenMappingFrozen(stratoToken, representationToken);
    }

    function migrateTokenMapping(
        address stratoToken,
        address newRepresentationToken,
        bool freezeRoute
    ) external onlyRole(MAPPING_ADMIN_ROLE) whenPaused {
        address currentRepresentationToken = stratoToRepresentation[stratoToken];
        if (currentRepresentationToken == address(0)) revert TokenNotMapped();
        if (newRepresentationToken == address(0)) revert InvalidAddress();
        if (routeFrozen[stratoToken]) revert RouteFrozen();
        if (representationToStrato[newRepresentationToken] != address(0)) {
            revert RepresentationAlreadyMapped();
        }
        if (IERC20(currentRepresentationToken).totalSupply() != 0) revert RouteHasSupply();

        representationToStrato[currentRepresentationToken] = address(0);
        stratoToRepresentation[stratoToken] = newRepresentationToken;
        representationToStrato[newRepresentationToken] = stratoToken;
        routeActive[stratoToken] = true;
        routeFrozen[stratoToken] = freezeRoute;

        emit TokenMappingMigrated(
            stratoToken,
            currentRepresentationToken,
            newRepresentationToken,
            freezeRoute
        );
    }

    function setAttestationSigner(
        address signer,
        bool enabled
    ) external onlyRole(ATTESTATION_ADMIN_ROLE) {
        if (signer == address(0)) revert InvalidAddress();
        bool currentlyEnabled = attestationSigners[signer];
        if (currentlyEnabled == enabled) {
            return;
        }

        if (enabled) {
            unchecked {
                ++attestationSignerCount;
            }
        } else {
            uint8 newSignerCount = attestationSignerCount - 1;
            if (attestationThreshold > newSignerCount) revert InvalidAttestationThreshold();
            attestationSignerCount = newSignerCount;
        }

        attestationSigners[signer] = enabled;
        signerSetVersion++;
        emit AttestationSignerUpdated(signer, enabled);
    }

    function setAttestationThreshold(
        uint8 threshold
    ) external onlyRole(ATTESTATION_ADMIN_ROLE) {
        if (threshold < 2 || threshold > attestationSignerCount) {
            revert InvalidAttestationThreshold();
        }
        if (attestationThreshold == threshold) return;

        attestationThreshold = threshold;
        signerSetVersion++;
        emit AttestationThresholdUpdated(threshold);
    }

    function setMaxAttestationValiditySeconds(
        uint256 validitySeconds
    ) external onlyRole(ATTESTATION_ADMIN_ROLE) {
        if (validitySeconds == 0) revert InvalidAttestation();
        uint256 previousValiditySeconds = maxAttestationValiditySeconds;
        maxAttestationValiditySeconds = validitySeconds;
        emit MaxAttestationValidityUpdated(previousValiditySeconds, validitySeconds);
    }

    function setSourceBridge(
        uint256 sourceChainId,
        address sourceBridge,
        bool enabled
    ) external onlyRole(ATTESTATION_ADMIN_ROLE) {
        if (sourceChainId == 0 || sourceBridge == address(0)) revert InvalidAttestation();
        sourceBridges[sourceChainId][sourceBridge] = enabled;
        emit SourceBridgeUpdated(sourceChainId, sourceBridge, enabled);
    }

    function setMinRedemptionAmount(
        address representationToken,
        uint256 minAmount
    ) external onlyRole(MAPPING_ADMIN_ROLE) {
        if (representationToStrato[representationToken] == address(0)) revert TokenNotMapped();
        minRedemptionAmount[representationToken] = minAmount;
        emit MinRedemptionAmountUpdated(representationToken, minAmount);
    }

    function setMintPaused(bool paused_) external {
        if (paused_) {
            _checkRole(PAUSER_ROLE);
        } else {
            _checkRole(UNPAUSER_ROLE);
        }
        mintsPaused = paused_;
        emit MintPauseUpdated(paused_);
    }

    function setRedemptionsPaused(bool paused_) external {
        if (paused_) {
            _checkRole(PAUSER_ROLE);
        } else {
            _checkRole(UNPAUSER_ROLE);
        }
        redemptionsPaused = paused_;
        emit RedemptionPauseUpdated(paused_);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(UNPAUSER_ROLE) {
        _unpause();
    }

    function _authorizeUpgrade(address) internal override onlyRole(UPGRADER_ROLE) {}

    function version() external pure returns (string memory) {
        return "1.2.0";
    }

}
