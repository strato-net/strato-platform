// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

interface IDepositCommitments {
    function depositCommitments(uint256 depositId) external view returns (bytes32);
}

/// @title ExternalBridgeVault
/// @notice Holds canonical external assets and releases them against threshold-signed STRATO withdrawal authorizations.
contract ExternalBridgeVault is
    Initializable,
    AccessControlUpgradeable,
    ReentrancyGuardUpgradeable,
    PausableUpgradeable,
    EIP712Upgradeable,
    UUPSUpgradeable
{
    using ECDSA for bytes32;
    using SafeERC20 for IERC20;

    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    bytes32 public constant POLICY_ADMIN_ROLE = keccak256("POLICY_ADMIN_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant UNPAUSER_ROLE = keccak256("UNPAUSER_ROLE");
    bytes32 public constant ATTESTATION_ADMIN_ROLE = keccak256("ATTESTATION_ADMIN_ROLE");
    bytes32 public constant LARGE_WITHDRAWAL_APPROVER_ROLE =
        keccak256("LARGE_WITHDRAWAL_APPROVER_ROLE");

    bytes32 private constant WITHDRAWAL_AUTHORIZATION_TYPEHASH = keccak256(
        "WithdrawalAuthorization(uint256 sourceChainId,address sourceBridge,uint256 sourceWithdrawalId,uint256 destinationChainId,address destinationVault,address token,address recipient,uint256 amount,uint256 notBefore,uint256 deadline,uint256 signerSetVersion)"
    );
    bytes32 private constant WITHDRAWAL_REVIEW_TYPEHASH = keccak256(
        "WithdrawalReview(uint256 sourceChainId,address sourceBridge,uint256 sourceWithdrawalId,uint256 destinationChainId,address destinationVault,address token,address recipient,uint256 amount)"
    );
    bytes32 private constant DEPOSIT_REFUND_REVIEW_TYPEHASH = keccak256(
        "DepositRefundReview(uint256 sourceChainId,address sourceBridge,uint256 destinationChainId,address destinationVault,address depositRouter,uint256 depositId,address token,address recipient,uint256 amount)"
    );

    enum ReservationStatus {
        NONE,
        RESERVED,
        RELEASED,
        CANCELLED
    }

    struct WithdrawalAuthorization {
        uint256 sourceChainId;
        address sourceBridge;
        uint256 sourceWithdrawalId;
        uint256 destinationChainId;
        address destinationVault;
        address token;
        address recipient;
        uint256 amount;
        uint256 notBefore;
        uint256 deadline;
        uint256 signerSetVersion;
    }

    struct Reservation {
        ReservationStatus status;
        address token;
        address recipient;
        uint256 amount;
        uint256 deadline;
        bytes32 authorizationDigest;
    }

    struct TokenPolicy {
        bool enabled;
        uint256 maxPerWithdrawal;
        uint256 bucketCapacity;
        uint256 refillRate;
        uint256 lastRefillAt;
        uint256 consumedCapacity;
        uint256 manualReviewThreshold;
    }

    mapping(address => TokenPolicy) public tokenPolicies;
    mapping(address => uint256) public totalReserved;
    mapping(bytes32 => Reservation) public reservations;
    mapping(address => bool) public attestationSigners;
    mapping(bytes32 => uint256) public largeWithdrawalApprovalDeadline;
    mapping(uint256 => mapping(address => bool)) public sourceBridges;

    uint8 public attestationThreshold;
    uint8 public attestationSignerCount;
    uint256 public signerSetVersion;
    uint256 public maxAuthorizationValiditySeconds;
    mapping(bytes32 => bool) public refundedDeposits;
    mapping(bytes32 => uint256) public depositRefundApprovalDeadline;
    // Deposit routers whose stored deposit commitments this vault accepts for refunds.
    mapping(address => bool) public depositRouters;

    struct DepositRefundAuthorization {
        uint256 sourceChainId;
        address sourceBridge;
        uint256 destinationChainId;
        address destinationVault;
        address depositRouter;
        uint256 depositId;
        address token;
        address recipient;
        uint256 amount;
        uint256 deadline;
        uint256 signerSetVersion;
    }
    bytes32 private constant DEPOSIT_REFUND_TYPEHASH = keccak256(
        "DepositRefundAuthorization(uint256 sourceChainId,address sourceBridge,uint256 destinationChainId,address destinationVault,address depositRouter,uint256 depositId,address token,address recipient,uint256 amount,uint256 deadline,uint256 signerSetVersion)"
    );
    event DepositRefunded(bytes32 indexed refundId, address indexed depositRouter, uint256 indexed depositId, address token, address recipient, uint256 amount);
    event DepositRefundApproved(bytes32 indexed reviewDigest, uint256 approvalDeadline);
    event DepositRefundApprovalRevoked(bytes32 indexed reviewDigest);

    function depositRefundId(address depositRouter, uint256 depositId) public pure returns (bytes32) {
        // A physical deposit is refundable once, even across source-bridge migrations.
        return keccak256(abi.encode(depositRouter, depositId));
    }

    function depositRefundReviewDigest(DepositRefundAuthorization calldata a) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(
            DEPOSIT_REFUND_REVIEW_TYPEHASH,
            a.sourceChainId,
            a.sourceBridge,
            a.destinationChainId,
            a.destinationVault,
            a.depositRouter,
            a.depositId,
            a.token,
            a.recipient,
            a.amount
        )));
    }

    function refundDeposit(DepositRefundAuthorization calldata a, bytes[] calldata signatures) external nonReentrant whenNotPaused {
        if (a.destinationChainId != block.chainid || a.destinationVault != address(this) ||
            a.depositRouter == address(0) || a.depositId == 0 || a.recipient == address(0) || a.amount == 0) revert InvalidAuthorization();
        if (!sourceBridges[a.sourceChainId][a.sourceBridge]) revert SourceBridgeDisabled();
        if (a.deadline < block.timestamp) revert AuthorizationExpired();
        if (a.deadline > block.timestamp + maxAuthorizationValiditySeconds) revert AuthorizationValidityTooLong();
        if (a.signerSetVersion != signerSetVersion) revert StaleSignerSet();
        bytes32 refundId = depositRefundId(a.depositRouter, a.depositId);
        if (refundedDeposits[refundId]) revert InvalidReservationState();
        if (!depositRouters[a.depositRouter]) revert DepositRouterDisabled();
        if (
            IDepositCommitments(a.depositRouter).depositCommitments(a.depositId) !=
            keccak256(abi.encode(a.token, a.recipient, a.amount))
        ) revert InvalidDepositCommitment();
        _verifyAttestationSignatures(_hashTypedDataV4(keccak256(abi.encode(DEPOSIT_REFUND_TYPEHASH, a))), signatures);
        bytes32 reviewDigest = depositRefundReviewDigest(a);
        if (depositRefundApprovalDeadline[reviewDigest] < a.deadline) revert DepositRefundApprovalRequired();
        if (availableLiquidity(a.token) < a.amount) revert InsufficientLiquidity();
        delete depositRefundApprovalDeadline[reviewDigest];
        refundedDeposits[refundId] = true;
        if (a.token == address(0)) {
            (bool sent,) = payable(a.recipient).call{value: a.amount}("");
            if (!sent) revert ETHTransferFailed();
        } else {
            IERC20(a.token).safeTransfer(a.recipient, a.amount);
        }
        emit DepositRefunded(refundId, a.depositRouter, a.depositId, a.token, a.recipient, a.amount);
    }

    event TokenPolicyUpdated(
        address indexed token,
        bool enabled,
        uint256 maxPerWithdrawal,
        uint256 bucketCapacity,
        uint256 refillRate,
        uint256 manualReviewThreshold
    );
    event WithdrawalReserved(
        bytes32 indexed reservationId,
        bytes32 indexed authorizationDigest,
        uint256 indexed sourceWithdrawalId,
        address token,
        address recipient,
        uint256 amount,
        uint256 deadline
    );
    event WithdrawalReleased(
        bytes32 indexed reservationId,
        address indexed token,
        address indexed recipient,
        uint256 amount
    );
    event WithdrawalCancelled(bytes32 indexed reservationId);
    event LargeWithdrawalApproved(
        bytes32 indexed authorizationDigest,
        uint256 approvalDeadline
    );
    event LargeWithdrawalApprovalRevoked(bytes32 indexed authorizationDigest);
    event AttestationSignerUpdated(
        address indexed signer,
        bool enabled,
        uint256 signerSetVersion
    );
    event AttestationThresholdUpdated(
        uint8 threshold,
        uint256 signerSetVersion
    );
    event MaxAuthorizationValidityUpdated(
        uint256 previousValiditySeconds,
        uint256 newValiditySeconds
    );
    event SourceBridgeUpdated(
        uint256 indexed sourceChainId,
        address indexed sourceBridge,
        bool enabled
    );
    event DepositRouterUpdated(address indexed depositRouter, bool enabled);

    error InvalidAddress();
    error InvalidAmount();
    error InvalidAuthorization();
    error AuthorizationNotReady();
    error AuthorizationExpired();
    error AuthorizationValidityTooLong();
    error InvalidAttestationThreshold();
    error BadAttestationSignatures();
    error StaleSignerSet();
    error SourceBridgeDisabled();
    error TokenDisabled();
    error PerWithdrawalLimitExceeded();
    error BucketCapacityExceeded();
    error InsufficientLiquidity();
    error LargeWithdrawalApprovalRequired();
    error DepositRefundApprovalRequired();
    error DepositRouterDisabled();
    error InvalidDepositCommitment();
    error InvalidReservationState();
    error ReservationNotExpired();
    error ETHTransferFailed();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address defaultAdmin,
        address upgrader,
        address policyAdmin,
        address guardian,
        address unpauser,
        address attestationAdmin,
        address largeWithdrawalApprover
    ) external initializer {
        if (
            defaultAdmin == address(0) ||
            upgrader == address(0) ||
            policyAdmin == address(0) ||
            guardian == address(0) ||
            unpauser == address(0) ||
            attestationAdmin == address(0) ||
            largeWithdrawalApprover == address(0)
        ) {
            revert InvalidAddress();
        }

        __AccessControl_init();
        __ReentrancyGuard_init();
        __Pausable_init();
        __EIP712_init("ExternalBridgeVault", "1");
        __UUPSUpgradeable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, defaultAdmin);
        _grantRole(UPGRADER_ROLE, upgrader);
        _grantRole(POLICY_ADMIN_ROLE, policyAdmin);
        _grantRole(PAUSER_ROLE, guardian);
        _grantRole(UNPAUSER_ROLE, unpauser);
        _grantRole(ATTESTATION_ADMIN_ROLE, attestationAdmin);
        _grantRole(
            LARGE_WITHDRAWAL_APPROVER_ROLE,
            largeWithdrawalApprover
        );

        signerSetVersion = 1;
        maxAuthorizationValiditySeconds = 30 minutes;
    }

    function reserve(
        WithdrawalAuthorization calldata authorization,
        bytes[] calldata signatures
    ) external whenNotPaused nonReentrant returns (bytes32 reservationId) {
        bytes32 digest = _validateAuthorization(authorization);
        reservationId = getReservationId(
            authorization.sourceChainId,
            authorization.sourceBridge,
            authorization.sourceWithdrawalId
        );

        if (reservations[reservationId].status != ReservationStatus.NONE) {
            revert InvalidReservationState();
        }

        _verifyAttestationSignatures(digest, signatures);

        TokenPolicy storage policy = tokenPolicies[authorization.token];
        _refillBucket(policy);

        uint256 available = _availableCapacity(policy, totalReserved[authorization.token]);
        if (authorization.amount > available) {
            revert BucketCapacityExceeded();
        }

        if (
            _assetBalance(authorization.token) <
            totalReserved[authorization.token] + authorization.amount
        ) {
            revert InsufficientLiquidity();
        }

        if (
            policy.manualReviewThreshold != 0 &&
            authorization.amount > policy.manualReviewThreshold
        ) {
            bytes32 reviewDigest = withdrawalReviewDigest(authorization);
            if (
                largeWithdrawalApprovalDeadline[reviewDigest] <
                authorization.deadline
            ) {
                revert LargeWithdrawalApprovalRequired();
            }
            delete largeWithdrawalApprovalDeadline[reviewDigest];
        }

        totalReserved[authorization.token] += authorization.amount;
        reservations[reservationId] = Reservation({
            status: ReservationStatus.RESERVED,
            token: authorization.token,
            recipient: authorization.recipient,
            amount: authorization.amount,
            deadline: authorization.deadline,
            authorizationDigest: digest
        });

        emit WithdrawalReserved(
            reservationId,
            digest,
            authorization.sourceWithdrawalId,
            authorization.token,
            authorization.recipient,
            authorization.amount,
            authorization.deadline
        );
    }

    function release(
        bytes32 reservationId
    ) external whenNotPaused nonReentrant {
        Reservation storage reservation = reservations[reservationId];
        if (reservation.status != ReservationStatus.RESERVED) {
            revert InvalidReservationState();
        }
        if (block.timestamp > reservation.deadline) {
            revert AuthorizationExpired();
        }

        TokenPolicy storage policy = tokenPolicies[reservation.token];
        if (!policy.enabled) revert TokenDisabled();
        _refillBucket(policy);

        reservation.status = ReservationStatus.RELEASED;
        totalReserved[reservation.token] -= reservation.amount;
        policy.consumedCapacity += reservation.amount;

        if (reservation.token == address(0)) {
            (bool success, ) = reservation.recipient.call{
                value: reservation.amount
            }("");
            if (!success) revert ETHTransferFailed();
        } else {
            IERC20(reservation.token).safeTransfer(
                reservation.recipient,
                reservation.amount
            );
        }

        emit WithdrawalReleased(
            reservationId,
            reservation.token,
            reservation.recipient,
            reservation.amount
        );
    }

    function cancelExpired(bytes32 reservationId) external {
        Reservation storage reservation = reservations[reservationId];
        if (reservation.status != ReservationStatus.RESERVED) {
            revert InvalidReservationState();
        }
        if (block.timestamp <= reservation.deadline) {
            revert ReservationNotExpired();
        }

        reservation.status = ReservationStatus.CANCELLED;
        totalReserved[reservation.token] -= reservation.amount;

        emit WithdrawalCancelled(reservationId);
    }

    function approveLargeWithdrawal(
        bytes32 digest,
        uint256 approvalDeadline
    ) external onlyRole(LARGE_WITHDRAWAL_APPROVER_ROLE) {
        if (
            digest == bytes32(0) ||
            approvalDeadline < block.timestamp
        ) {
            revert InvalidAuthorization();
        }
        largeWithdrawalApprovalDeadline[digest] = approvalDeadline;
        emit LargeWithdrawalApproved(digest, approvalDeadline);
    }

    function revokeLargeWithdrawalApproval(
        bytes32 digest
    ) external onlyRole(LARGE_WITHDRAWAL_APPROVER_ROLE) {
        delete largeWithdrawalApprovalDeadline[digest];
        emit LargeWithdrawalApprovalRevoked(digest);
    }

    function approveDepositRefund(
        bytes32 reviewDigest,
        uint256 approvalDeadline
    ) external onlyRole(LARGE_WITHDRAWAL_APPROVER_ROLE) {
        if (
            reviewDigest == bytes32(0) ||
            approvalDeadline < block.timestamp
        ) {
            revert InvalidAuthorization();
        }
        depositRefundApprovalDeadline[reviewDigest] = approvalDeadline;
        emit DepositRefundApproved(reviewDigest, approvalDeadline);
    }

    function revokeDepositRefundApproval(
        bytes32 reviewDigest
    ) external onlyRole(LARGE_WITHDRAWAL_APPROVER_ROLE) {
        delete depositRefundApprovalDeadline[reviewDigest];
        emit DepositRefundApprovalRevoked(reviewDigest);
    }

    function setTokenPolicy(
        address token,
        bool enabled,
        uint256 maxPerWithdrawal,
        uint256 bucketCapacity,
        uint256 refillRate,
        uint256 manualReviewThreshold
    ) external onlyRole(POLICY_ADMIN_ROLE) {
        if (
            bucketCapacity == 0 || refillRate == 0 || refillRate > bucketCapacity ||
            maxPerWithdrawal > bucketCapacity || totalReserved[token] > bucketCapacity
        ) {
            revert InvalidAuthorization();
        }

        TokenPolicy storage policy = tokenPolicies[token];
        _refillBucket(policy);
        policy.enabled = enabled;
        policy.maxPerWithdrawal = maxPerWithdrawal;
        policy.bucketCapacity = bucketCapacity;
        policy.refillRate = refillRate;
        policy.manualReviewThreshold = manualReviewThreshold;

        emit TokenPolicyUpdated(
            token,
            enabled,
            maxPerWithdrawal,
            bucketCapacity,
            refillRate,
            manualReviewThreshold
        );
    }

    function setSourceBridge(
        uint256 sourceChainId,
        address sourceBridge,
        bool enabled
    ) external onlyRole(POLICY_ADMIN_ROLE) {
        if (sourceChainId == 0 || sourceBridge == address(0)) {
            revert InvalidAuthorization();
        }
        sourceBridges[sourceChainId][sourceBridge] = enabled;
        emit SourceBridgeUpdated(sourceChainId, sourceBridge, enabled);
    }

    function setDepositRouter(
        address depositRouter,
        bool enabled
    ) external onlyRole(POLICY_ADMIN_ROLE) {
        if (depositRouter == address(0)) revert InvalidAddress();
        depositRouters[depositRouter] = enabled;
        emit DepositRouterUpdated(depositRouter, enabled);
    }

    function setAttestationSigner(
        address signer,
        bool enabled
    ) external onlyRole(ATTESTATION_ADMIN_ROLE) {
        if (signer == address(0)) revert InvalidAddress();
        bool currentlyEnabled = attestationSigners[signer];
        if (currentlyEnabled == enabled) return;

        if (enabled) {
            if (attestationSignerCount == type(uint8).max) revert InvalidAttestationThreshold();
            ++attestationSignerCount;
        } else {
            uint8 newSignerCount = attestationSignerCount - 1;
            if (attestationThreshold > newSignerCount) {
                revert InvalidAttestationThreshold();
            }
            attestationSignerCount = newSignerCount;
        }

        attestationSigners[signer] = enabled;
        ++signerSetVersion;
        emit AttestationSignerUpdated(signer, enabled, signerSetVersion);
    }

    function setAttestationThreshold(
        uint8 threshold
    ) external onlyRole(ATTESTATION_ADMIN_ROLE) {
        if (threshold < 2 || threshold > attestationSignerCount) {
            revert InvalidAttestationThreshold();
        }
        if (attestationThreshold == threshold) return;

        attestationThreshold = threshold;
        ++signerSetVersion;
        emit AttestationThresholdUpdated(threshold, signerSetVersion);
    }

    function setMaxAuthorizationValiditySeconds(
        uint256 validitySeconds
    ) external onlyRole(ATTESTATION_ADMIN_ROLE) {
        if (validitySeconds == 0 || validitySeconds > 30 minutes) revert InvalidAuthorization();
        uint256 previousValiditySeconds = maxAuthorizationValiditySeconds;
        maxAuthorizationValiditySeconds = validitySeconds;
        emit MaxAuthorizationValidityUpdated(
            previousValiditySeconds,
            validitySeconds
        );
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(UNPAUSER_ROLE) {
        _unpause();
    }

    function authorizationDigest(
        WithdrawalAuthorization calldata authorization
    ) public view returns (bytes32) {
        return
            _hashTypedDataV4(
                keccak256(
                    abi.encode(
                        WITHDRAWAL_AUTHORIZATION_TYPEHASH,
                        authorization.sourceChainId,
                        authorization.sourceBridge,
                        authorization.sourceWithdrawalId,
                        authorization.destinationChainId,
                        authorization.destinationVault,
                        authorization.token,
                        authorization.recipient,
                        authorization.amount,
                        authorization.notBefore,
                        authorization.deadline,
                        authorization.signerSetVersion
                    )
                )
            );
    }

    function withdrawalReviewDigest(
        WithdrawalAuthorization calldata authorization
    ) public view returns (bytes32) {
        return
            _hashTypedDataV4(
                keccak256(
                    abi.encode(
                        WITHDRAWAL_REVIEW_TYPEHASH,
                        authorization.sourceChainId,
                        authorization.sourceBridge,
                        authorization.sourceWithdrawalId,
                        authorization.destinationChainId,
                        authorization.destinationVault,
                        authorization.token,
                        authorization.recipient,
                        authorization.amount
                    )
                )
            );
    }

    function getReservationId(
        uint256 sourceChainId,
        address sourceBridge,
        uint256 sourceWithdrawalId
    ) public pure returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    sourceChainId,
                    sourceBridge,
                    sourceWithdrawalId
                )
            );
    }

    function availableLiquidity(address token) public view returns (uint256) {
        uint256 balance = _assetBalance(token);
        uint256 reserved = totalReserved[token];
        return balance > reserved ? balance - reserved : 0;
    }

    function _validateAuthorization(
        WithdrawalAuthorization calldata authorization
    ) internal view returns (bytes32 digest) {
        if (
            authorization.sourceChainId == 0 ||
            authorization.sourceBridge == address(0) ||
            authorization.sourceWithdrawalId == 0 ||
            authorization.destinationChainId != block.chainid ||
            authorization.destinationVault != address(this)
        ) {
            revert InvalidAuthorization();
        }
        if (authorization.recipient == address(0)) revert InvalidAddress();
        if (authorization.amount == 0) revert InvalidAmount();
        if (
            !sourceBridges[
                authorization.sourceChainId
            ][authorization.sourceBridge]
        ) {
            revert SourceBridgeDisabled();
        }
        if (authorization.notBefore > block.timestamp) {
            revert AuthorizationNotReady();
        }
        if (authorization.deadline < block.timestamp) {
            revert AuthorizationExpired();
        }
        if (authorization.deadline < authorization.notBefore) {
            revert InvalidAuthorization();
        }
        if (
            authorization.deadline >
            authorization.notBefore + maxAuthorizationValiditySeconds
        ) {
            revert AuthorizationValidityTooLong();
        }
        if (authorization.signerSetVersion != signerSetVersion) {
            revert StaleSignerSet();
        }

        TokenPolicy storage policy = tokenPolicies[authorization.token];
        if (!policy.enabled) revert TokenDisabled();
        if (
            policy.maxPerWithdrawal != 0 &&
            authorization.amount > policy.maxPerWithdrawal
        ) {
            revert PerWithdrawalLimitExceeded();
        }

        digest = authorizationDigest(authorization);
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
        for (uint256 i = 0; i < signatures.length; i++) {
            address signer = digest.recover(signatures[i]);
            if (!attestationSigners[signer] || signer <= previousSigner) {
                revert BadAttestationSignatures();
            }
            previousSigner = signer;
        }
    }

    function _remainingConsumption(TokenPolicy storage policy) internal view returns (uint256) {
        uint256 elapsed = block.timestamp - policy.lastRefillAt;
        if (policy.refillRate == 0) return policy.consumedCapacity;
        if (elapsed > policy.consumedCapacity / policy.refillRate) return 0;
        return policy.consumedCapacity - elapsed * policy.refillRate;
    }

    function _refillBucket(TokenPolicy storage policy) internal {
        policy.consumedCapacity = _remainingConsumption(policy);
        policy.lastRefillAt = block.timestamp;
    }

    function _availableCapacity(TokenPolicy storage policy, uint256 reserved) internal view returns (uint256) {
        uint256 consumed = _remainingConsumption(policy);
        if (consumed >= policy.bucketCapacity || reserved >= policy.bucketCapacity - consumed) return 0;
        return policy.bucketCapacity - consumed - reserved;
    }

    /// @notice Retry time assumes no new withdrawals. uint256.max means reservations must clear first.
    function withdrawalCapacity(address token, uint256 amount) external view returns (uint256 available, uint256 retryAfterSeconds) {
        TokenPolicy storage policy = tokenPolicies[token];
        if (!policy.enabled) revert TokenDisabled();
        if (amount == 0) revert InvalidAmount();
        if (policy.maxPerWithdrawal != 0 && amount > policy.maxPerWithdrawal) revert PerWithdrawalLimitExceeded();
        if (amount > policy.bucketCapacity) revert BucketCapacityExceeded();
        uint256 reserved = totalReserved[token];
        available = _availableCapacity(policy, reserved);
        if (amount <= available) return (available, 0);
        if (amount > policy.bucketCapacity - reserved) return (available, type(uint256).max);
        uint256 deficit = _remainingConsumption(policy) - (policy.bucketCapacity - reserved - amount);
        retryAfterSeconds = deficit / policy.refillRate + (deficit % policy.refillRate == 0 ? 0 : 1);
    }

    function _assetBalance(address token) internal view returns (uint256) {
        return
            token == address(0)
                ? address(this).balance
                : IERC20(token).balanceOf(address(this));
    }

    function _authorizeUpgrade(
        address
    ) internal override onlyRole(UPGRADER_ROLE) {}

    function version() external pure returns (string memory) {
        return "1.0.0";
    }

    receive() external payable {}
}
