const { expect } = require("chai");
const { ethers, upgrades } = require("hardhat");
const { time } = require("@nomicfoundation/hardhat-network-helpers");

describe("ExternalBridgeVault", function () {
  let admin;
  let upgrader;
  let policyAdmin;
  let guardian;
  let unpauser;
  let attestationAdmin;
  let largeWithdrawalApprover;
  let signerOne;
  let signerTwo;
  let executor;
  let recipient;
  let other;
  let vault;
  let token;
  let sourceBridge;

  const sourceChainId = 2001n;
  const sourceWithdrawalId = 17n;

  const authorizationTypes = {
    WithdrawalAuthorization: [
      { name: "sourceChainId", type: "uint256" },
      { name: "sourceBridge", type: "address" },
      { name: "sourceWithdrawalId", type: "uint256" },
      { name: "destinationChainId", type: "uint256" },
      { name: "destinationVault", type: "address" },
      { name: "token", type: "address" },
      { name: "recipient", type: "address" },
      { name: "amount", type: "uint256" },
      { name: "notBefore", type: "uint256" },
      { name: "deadline", type: "uint256" },
      { name: "signerSetVersion", type: "uint256" },
    ],
  };

  async function buildAuthorization(overrides = {}) {
    const network = await ethers.provider.getNetwork();
    const block = await ethers.provider.getBlock("latest");

    return {
      sourceChainId,
      sourceBridge,
      sourceWithdrawalId,
      destinationChainId: network.chainId,
      destinationVault: await vault.getAddress(),
      token: await token.getAddress(),
      recipient: recipient.address,
      amount: 100n,
      notBefore: BigInt(block.timestamp),
      deadline: BigInt(block.timestamp + 30 * 60),
      signerSetVersion: await vault.signerSetVersion(),
      ...overrides,
    };
  }

  async function signAuthorization(signer, authorization) {
    const network = await ethers.provider.getNetwork();
    return signer.signTypedData(
      {
        name: "ExternalBridgeVault",
        version: "1",
        chainId: network.chainId,
        verifyingContract: await vault.getAddress(),
      },
      authorizationTypes,
      authorization,
    );
  }

  async function thresholdSignatures(authorization) {
    const signed = await Promise.all(
      [signerOne, signerTwo].map(async (signer) => ({
        address: signer.address,
        signature: await signAuthorization(signer, authorization),
      })),
    );
    return signed
      .sort((a, b) =>
        a.address.toLowerCase().localeCompare(b.address.toLowerCase()),
      )
      .map(({ signature }) => signature);
  }

  async function reserve(authorization) {
    const signatures = await thresholdSignatures(authorization);
    await vault.connect(executor).reserve(authorization, signatures);
    return vault.getReservationId(
      authorization.sourceChainId,
      authorization.sourceBridge,
      authorization.sourceWithdrawalId,
    );
  }

  beforeEach(async function () {
    [
      admin,
      upgrader,
      policyAdmin,
      guardian,
      unpauser,
      attestationAdmin,
      largeWithdrawalApprover,
      signerOne,
      signerTwo,
      executor,
      recipient,
      other,
    ] = await ethers.getSigners();

    sourceBridge = ethers.Wallet.createRandom().address;

    const Token = await ethers.getContractFactory("MockDepositToken");
    token = await Token.deploy();
    await token.waitForDeployment();

    const Vault = await ethers.getContractFactory("ExternalBridgeVault");
    vault = await upgrades.deployProxy(
      Vault,
      [
        admin.address,
        upgrader.address,
        policyAdmin.address,
        guardian.address,
        unpauser.address,
        attestationAdmin.address,
        largeWithdrawalApprover.address,
      ],
      { initializer: "initialize" },
    );
    await vault.waitForDeployment();

    await vault.connect(attestationAdmin).setAttestationSigner(signerOne.address, true);
    await vault.connect(attestationAdmin).setAttestationSigner(signerTwo.address, true);
    await vault.connect(attestationAdmin).setAttestationThreshold(2);
    await vault.connect(policyAdmin).setSourceBridge(sourceChainId, sourceBridge, true);
    await vault.connect(policyAdmin).setTokenPolicy(
      await token.getAddress(),
      true,
      1_000n,
      2_000n,
      1n,
      500n,
    );
    await token.mint(await vault.getAddress(), 5_000n);
  });

  it("assigns each administrative role independently", async function () {
    expect(await vault.hasRole(await vault.DEFAULT_ADMIN_ROLE(), admin.address)).to.equal(true);
    expect(await vault.hasRole(await vault.UPGRADER_ROLE(), upgrader.address)).to.equal(true);
    expect(await vault.hasRole(await vault.POLICY_ADMIN_ROLE(), policyAdmin.address)).to.equal(true);
    expect(await vault.hasRole(await vault.PAUSER_ROLE(), guardian.address)).to.equal(true);
    expect(await vault.hasRole(await vault.UNPAUSER_ROLE(), unpauser.address)).to.equal(true);
    expect(
      await vault.hasRole(await vault.ATTESTATION_ADMIN_ROLE(), attestationAdmin.address),
    ).to.equal(true);
    expect(
      await vault.hasRole(
        await vault.LARGE_WITHDRAWAL_APPROVER_ROLE(),
        largeWithdrawalApprover.address,
      ),
    ).to.equal(true);
    expect(await vault.hasRole(await vault.PAUSER_ROLE(), admin.address)).to.equal(false);
  });

  it("reserves and releases ERC-20 liquidity with threshold signatures", async function () {
    const authorization = await buildAuthorization();
    const signatures = await thresholdSignatures(authorization);
    const reservationId = await vault.getReservationId(
      sourceChainId,
      sourceBridge,
      sourceWithdrawalId,
    );

    await expect(vault.connect(executor).reserve(authorization, signatures))
      .to.emit(vault, "WithdrawalReserved")
      .withArgs(
        reservationId,
        await vault.authorizationDigest(authorization),
        sourceWithdrawalId,
        await token.getAddress(),
        recipient.address,
        100n,
        authorization.deadline,
      );

    expect(await vault.totalReserved(await token.getAddress())).to.equal(100n);
    expect(await vault.availableLiquidity(await token.getAddress())).to.equal(
      4_900n,
    );

    await expect(vault.connect(other).release(reservationId))
      .to.emit(vault, "WithdrawalReleased")
      .withArgs(
        reservationId,
        await token.getAddress(),
        recipient.address,
        100n,
      );

    expect(await token.balanceOf(recipient.address)).to.equal(100n);
    expect(await vault.totalReserved(await token.getAddress())).to.equal(0n);
    expect((await vault.reservations(reservationId)).status).to.equal(2n);
  });

  it("rejects an authorization without the configured signer threshold", async function () {
    const authorization = await buildAuthorization();
    const signature = await signAuthorization(signerOne, authorization);

    await expect(
      vault.connect(executor).reserve(authorization, [signature]),
    ).to.be.revertedWithCustomError(vault, "InvalidAttestationThreshold");
  });

  it("keeps authorizations valid when the threshold is set to its current value", async function () {
    const authorization = await buildAuthorization();
    const signatures = await thresholdSignatures(authorization);
    const version = await vault.signerSetVersion();

    await vault.connect(attestationAdmin).setAttestationThreshold(2);

    expect(await vault.signerSetVersion()).to.equal(version);
    await expect(vault.connect(executor).reserve(authorization, signatures))
      .to.emit(vault, "WithdrawalReserved");
  });

  it("rejects an authorization signed by an unknown signer", async function () {
    const authorization = await buildAuthorization();
    const signatures = await Promise.all(
      [signerOne, other].map(async (signer) => ({
        address: signer.address,
        signature: await signAuthorization(signer, authorization),
      })),
    );
    signatures.sort((a, b) =>
      a.address.toLowerCase().localeCompare(b.address.toLowerCase()),
    );

    await expect(
      vault
        .connect(executor)
        .reserve(
          authorization,
          signatures.map(({ signature }) => signature),
        ),
    ).to.be.revertedWithCustomError(vault, "BadAttestationSignatures");
  });

  it("permanently rejects a duplicate withdrawal identity", async function () {
    const authorization = await buildAuthorization();
    const signatures = await thresholdSignatures(authorization);
    await vault.connect(executor).reserve(authorization, signatures);

    await expect(
      vault.connect(executor).reserve(authorization, signatures),
    ).to.be.revertedWithCustomError(vault, "InvalidReservationState");
  });

  it("cancels an expired reservation and prevents release", async function () {
    const authorization = await buildAuthorization();
    const reservationId = await reserve(authorization);

    await expect(
      vault.connect(other).cancelExpired(reservationId),
    ).to.be.revertedWithCustomError(vault, "ReservationNotExpired");

    await time.increaseTo(authorization.deadline + 1n);

    await expect(vault.connect(other).cancelExpired(reservationId))
      .to.emit(vault, "WithdrawalCancelled")
      .withArgs(reservationId);

    expect(await vault.totalReserved(await token.getAddress())).to.equal(0n);
    expect((await vault.reservations(reservationId)).status).to.equal(3n);
    await expect(
      vault.connect(executor).release(reservationId),
    ).to.be.revertedWithCustomError(vault, "InvalidReservationState");
  });

  it("requires Safe review approval above the configured threshold", async function () {
    const authorization = await buildAuthorization({ amount: 501n });
    const signatures = await thresholdSignatures(authorization);

    await expect(
      vault.connect(executor).reserve(authorization, signatures),
    ).to.be.revertedWithCustomError(
      vault,
      "LargeWithdrawalApprovalRequired",
    );

    const digest = await vault.withdrawalReviewDigest(authorization);
    await vault.connect(largeWithdrawalApprover).approveLargeWithdrawal(
      digest,
      authorization.deadline + 24n * 60n * 60n,
    );
    await time.increase(1);
    const refreshedAuthorization = await buildAuthorization({ amount: 501n });
    expect(
      await vault.withdrawalReviewDigest(refreshedAuthorization),
    ).to.equal(digest);
    const refreshedSignatures = await thresholdSignatures(
      refreshedAuthorization,
    );
    await expect(
      vault
        .connect(executor)
        .reserve(refreshedAuthorization, refreshedSignatures),
    ).to
      .emit(vault, "WithdrawalReserved");
  });

  it("prevents non-governance accounts from approving large withdrawals", async function () {
    const authorization = await buildAuthorization({ amount: 501n });
    const digest = await vault.withdrawalReviewDigest(authorization);

    await expect(
      vault
        .connect(other)
        .approveLargeWithdrawal(digest, authorization.deadline),
    ).to.be.revertedWithCustomError(vault, "AccessControlUnauthorizedAccount");
  });

  it("reserves bucket capacity before external execution", async function () {
    await vault.connect(policyAdmin).setTokenPolicy(
      await token.getAddress(),
      true,
      150n,
      150n,
      1n,
      0n,
    );

    const first = await buildAuthorization({ amount: 100n });
    await reserve(first);

    const second = await buildAuthorization({
      sourceWithdrawalId: sourceWithdrawalId + 1n,
      amount: 51n,
    });
    const signatures = await thresholdSignatures(second);

    await expect(
      vault.connect(executor).reserve(second, signatures),
    ).to.be.revertedWithCustomError(vault, "BucketCapacityExceeded");
  });

  it("refills spent capacity gradually with rounded-up retry times", async function () {
    const asset = await token.getAddress();
    await vault.connect(policyAdmin).setTokenPolicy(asset, true, 100n, 100n, 3n, 0n);
    await vault.release(await reserve(await buildAuthorization()));
    const start = (await vault.tokenPolicies(asset)).lastRefillAt;
    expect(await vault.withdrawalCapacity(asset, 100n)).to.deep.equal([0n, 34n]);
    await time.increaseTo(start + 10n);
    expect(await vault.withdrawalCapacity(asset, 100n)).to.deep.equal([30n, 24n]);
    await time.increaseTo(start + 34n);
    expect(await vault.withdrawalCapacity(asset, 100n)).to.deep.equal([100n, 0n]);
    await reserve(await buildAuthorization({ sourceWithdrawalId: sourceWithdrawalId + 1n }));
  });

  it("holds capacity across time and frees cancelled reservations exactly once", async function () {
    const asset = await token.getAddress();
    await vault.connect(policyAdmin).setTokenPolicy(asset, true, 100n, 100n, 1n, 0n);
    const authorization = await buildAuthorization({ amount: 90n });
    const id = await reserve(authorization);
    await time.increase(500);
    expect(await vault.withdrawalCapacity(asset, 20n)).to.deep.equal([10n, ethers.MaxUint256]);
    await time.increaseTo(authorization.deadline + 1n);
    await vault.cancelExpired(id);
    expect(await vault.withdrawalCapacity(asset, 100n)).to.deep.equal([100n, 0n]);
    await expect(vault.cancelExpired(id)).to.be.revertedWithCustomError(vault, "InvalidReservationState");
  });

  it("converts concurrent holds into consumption without replenishing held capacity", async function () {
    const asset = await token.getAddress();
    await vault.connect(policyAdmin).setTokenPolicy(asset, true, 100n, 100n, 1n, 0n);
    const first = await reserve(await buildAuthorization({ amount: 60n }));
    const second = await reserve(await buildAuthorization({ amount: 40n, sourceWithdrawalId: sourceWithdrawalId + 1n }));
    await time.increase(500);
    expect((await vault.withdrawalCapacity(asset, 1n)).available).to.equal(0n);
    await vault.release(first);
    const start = (await vault.tokenPolicies(asset)).lastRefillAt;
    expect(await vault.totalReserved(asset)).to.equal(40n);
    expect((await vault.withdrawalCapacity(asset, 1n)).available).to.equal(0n);
    await time.increaseTo(start + 10n);
    expect((await vault.withdrawalCapacity(asset, 1n)).available).to.equal(10n);
    await vault.release(second);
    expect(await vault.totalReserved(asset)).to.equal(0n);
    expect((await vault.tokenPolicies(asset)).consumedCapacity).to.equal(89n);
  });

  it("requires Safe-approved withdrawals to fit the same bucket", async function () {
    const asset = await token.getAddress();
    await vault.connect(policyAdmin).setTokenPolicy(asset, true, 100n, 100n, 1n, 50n);
    const first = await buildAuthorization({ amount: 60n });
    await vault.connect(largeWithdrawalApprover).approveLargeWithdrawal(await vault.withdrawalReviewDigest(first), first.deadline);
    await reserve(first);
    const second = await buildAuthorization({ amount: 60n, sourceWithdrawalId: sourceWithdrawalId + 1n });
    await vault.connect(largeWithdrawalApprover).approveLargeWithdrawal(await vault.withdrawalReviewDigest(second), second.deadline);
    await expect(reserve(second)).to.be.revertedWithCustomError(vault, "BucketCapacityExceeded");
  });

  it("preserves spent capacity on immediate policy changes and protects holds", async function () {
    const asset = await token.getAddress();
    await vault.connect(policyAdmin).setTokenPolicy(asset, true, 100n, 100n, 1n, 0n);
    await vault.release(await reserve(await buildAuthorization()));
    await vault.connect(policyAdmin).setTokenPolicy(asset, true, 50n, 50n, 2n, 0n);
    const policy = await vault.tokenPolicies(asset);
    expect(policy.consumedCapacity).to.equal(99n);
    expect(await vault.withdrawalCapacity(asset, 50n)).to.deep.equal([0n, 50n]);
    await time.increaseTo(policy.lastRefillAt + 50n);
    await reserve(await buildAuthorization({ amount: 50n, sourceWithdrawalId: sourceWithdrawalId + 1n }));
    await expect(vault.connect(policyAdmin).setTokenPolicy(asset, true, 49n, 49n, 1n, 0n))
      .to.be.revertedWithCustomError(vault, "InvalidAuthorization");
    await expect(vault.connect(other).setTokenPolicy(asset, true, 100n, 100n, 1n, 0n))
      .to.be.revertedWithCustomError(vault, "AccessControlUnauthorizedAccount");
  });

  it("rejects impossible policies and safely bounds refill arithmetic", async function () {
    const asset = await token.getAddress();
    for (const [maximum, capacity, rate] of [[100n, 0n, 1n], [100n, 100n, 0n], [100n, 100n, 101n], [101n, 100n, 1n]]) {
      await expect(vault.connect(policyAdmin).setTokenPolicy(asset, true, maximum, capacity, rate, 0n))
        .to.be.revertedWithCustomError(vault, "InvalidAuthorization");
    }
    await vault.connect(policyAdmin).setTokenPolicy(asset, true, 0n, 100n, 1n, 0n);
    await expect(vault.withdrawalCapacity(asset, 101n)).to.be.revertedWithCustomError(vault, "BucketCapacityExceeded");
    await vault.connect(policyAdmin).setTokenPolicy(asset, true, 100n, ethers.MaxUint256, ethers.MaxUint256, 0n);
    await vault.release(await reserve(await buildAuthorization()));
    await time.increase(1000);
    expect((await vault.withdrawalCapacity(asset, 100n)).available).to.equal(ethers.MaxUint256);
  });

  it("invalidates unsigned authorizations when the signer set changes", async function () {
    const authorization = await buildAuthorization();
    const signatures = await thresholdSignatures(authorization);

    await vault.connect(attestationAdmin).setAttestationSigner(other.address, true);

    await expect(
      vault.connect(executor).reserve(authorization, signatures),
    ).to.be.revertedWithCustomError(vault, "StaleSignerSet");
  });

  it("rejects authorizations from an unconfigured STRATO bridge", async function () {
    const authorization = await buildAuthorization({
      sourceBridge: ethers.Wallet.createRandom().address,
    });
    const signatures = await thresholdSignatures(authorization);

    await expect(
      vault.connect(executor).reserve(authorization, signatures),
    ).to.be.revertedWithCustomError(vault, "SourceBridgeDisabled");
  });

  it("allows the guardian to pause but only governance to unpause", async function () {
    await vault.connect(guardian).pause();
    const authorization = await buildAuthorization();
    const signatures = await thresholdSignatures(authorization);

    await expect(
      vault.connect(executor).reserve(authorization, signatures),
    ).to.be.revertedWithCustomError(vault, "EnforcedPause");

    await expect(
      vault.connect(guardian).unpause(),
    ).to.be.revertedWithCustomError(vault, "AccessControlUnauthorizedAccount");

    await vault.connect(unpauser).unpause();
    await expect(vault.connect(executor).reserve(authorization, signatures)).to
      .emit(vault, "WithdrawalReserved");
  });

  it("reserves and releases native ETH", async function () {
    await vault.connect(policyAdmin).setTokenPolicy(
      ethers.ZeroAddress,
      true,
      ethers.parseEther("2"),
      ethers.parseEther("5"),
      1n,
      ethers.parseEther("1"),
    );
    await admin.sendTransaction({
      to: await vault.getAddress(),
      value: ethers.parseEther("3"),
    });

    const authorization = await buildAuthorization({
      token: ethers.ZeroAddress,
      amount: ethers.parseEther("0.5"),
    });
    const reservationId = await reserve(authorization);
    const balanceBefore = await ethers.provider.getBalance(recipient.address);

    await vault.connect(executor).release(reservationId);

    expect(await ethers.provider.getBalance(recipient.address)).to.equal(
      balanceBefore + ethers.parseEther("0.5"),
    );
  });
  it("rejects a one-signer threshold and prevents signer count wrap", async function () {
    await expect(vault.connect(attestationAdmin).setAttestationThreshold(1)).to.be.revertedWithCustomError(vault, "InvalidAttestationThreshold");
    for (let i = 0; i < 253; i++) {
      await vault.connect(attestationAdmin).setAttestationSigner(ethers.getAddress(ethers.toBeHex(1000 + i, 20)), true);
    }
    expect(await vault.attestationSignerCount()).to.equal(255);
    await expect(vault.connect(attestationAdmin).setAttestationSigner(ethers.getAddress(ethers.toBeHex(9999, 20)), true)).to.be.revertedWithCustomError(vault, "InvalidAttestationThreshold");
    expect(await vault.attestationSignerCount()).to.equal(255);
  });

  it("bounds authorization validity to thirty minutes", async function () {
    await expect(vault.connect(attestationAdmin).setMaxAuthorizationValiditySeconds(1801))
      .to.be.revertedWithCustomError(vault, "InvalidAuthorization");
    await vault.connect(attestationAdmin).setMaxAuthorizationValiditySeconds(900);
    expect(await vault.maxAuthorizationValiditySeconds()).to.equal(900);
  });

  describe("deposit refunds", function () {
    const refundTypes = { DepositRefundAuthorization: [
      ["sourceChainId", "uint256"], ["sourceBridge", "address"], ["destinationChainId", "uint256"],
      ["destinationVault", "address"], ["depositRouter", "address"], ["depositId", "uint256"],
      ["token", "address"], ["recipient", "address"], ["amount", "uint256"],
      ["deadline", "uint256"], ["signerSetVersion", "uint256"],
    ].map(([name, type]) => ({ name, type })) };
    let depositRouter;
    const commitment = (a) => ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(
      ["address", "address", "uint256"], [a.token, a.recipient, a.amount]));
    beforeEach(async function () {
      depositRouter = await (await ethers.getContractFactory("MockDepositCommitments")).deploy();
      await vault.connect(policyAdmin).setDepositRouter(await depositRouter.getAddress(), true);
    });
    async function refund(overrides = {}) {
      const a = { ...await buildAuthorization(), depositRouter: await depositRouter.getAddress(), depositId: 1n, ...overrides };
      await depositRouter.setDepositCommitment(a.depositId, commitment(a));
      const domain = { name: "ExternalBridgeVault", version: "1", chainId: a.destinationChainId, verifyingContract: await vault.getAddress() };
      const signers = [signerOne, signerTwo].sort((x, y) => x.address.toLowerCase().localeCompare(y.address.toLowerCase()));
      return [a, await Promise.all(signers.map(signer => signer.signTypedData(domain, refundTypes, a)))];
    }
    async function approveRefund(a) {
      const digest = await vault.depositRefundReviewDigest(a);
      await vault.connect(largeWithdrawalApprover).approveDepositRefund(digest, a.deadline);
      return digest;
    }
    it("returns the original asset once and prevents replay after source-bridge migration", async function () {
      const [a, signatures] = await refund();
      const digest = await approveRefund(a);
      await expect(vault.connect(executor).refundDeposit(a, signatures)).to.changeTokenBalances(token, [vault, recipient], [-100n, 100n]);
      expect(await vault.depositRefundApprovalDeadline(digest)).to.equal(0n);
      await expect(vault.refundDeposit(a, signatures)).to.be.revertedWithCustomError(vault, "InvalidReservationState");
      await vault.connect(policyAdmin).setSourceBridge(sourceChainId, other.address, true);
      const migrated = await refund({ sourceBridge: other.address });
      await expect(vault.refundDeposit(...migrated)).to.be.revertedWithCustomError(vault, "InvalidReservationState");
    });
    it("requires a Safe-role approval bound to the exact refund and consumes it", async function () {
      const [a, signatures] = await refund();
      const digest = await vault.depositRefundReviewDigest(a);
      expect(await vault.depositRefundReviewDigest({ ...a, deadline: a.deadline + 1n, signerSetVersion: a.signerSetVersion + 1n })).to.equal(digest);
      await expect(vault.refundDeposit(a, signatures)).to.be.revertedWithCustomError(vault, "DepositRefundApprovalRequired");
      await expect(vault.connect(other).approveDepositRefund(digest, a.deadline)).to.be.reverted;
      await vault.connect(largeWithdrawalApprover).approveDepositRefund(digest, a.deadline - 1n);
      await expect(vault.refundDeposit(a, signatures)).to.be.revertedWithCustomError(vault, "DepositRefundApprovalRequired");
      await vault.connect(largeWithdrawalApprover).approveDepositRefund(digest, a.deadline);
      const changed = await refund({ amount: a.amount + 1n });
      await expect(vault.refundDeposit(...changed)).to.be.revertedWithCustomError(vault, "DepositRefundApprovalRequired");
      await depositRouter.setDepositCommitment(a.depositId, commitment(a));
      await vault.connect(largeWithdrawalApprover).revokeDepositRefundApproval(digest);
      await expect(vault.refundDeposit(a, signatures)).to.be.revertedWithCustomError(vault, "DepositRefundApprovalRequired");
      await approveRefund(a);
      await vault.refundDeposit(a, signatures);
      expect(await vault.depositRefundApprovalDeadline(digest)).to.equal(0n);
    });
    it("requires quorum and rejects mutation of every signed field", async function () {
      const [a, signatures] = await refund();
      await expect(vault.refundDeposit(a, signatures.slice(0, 1))).to.be.reverted;
      await expect(vault.refundDeposit(a, [signatures[0], signatures[0]])).to.be.reverted;
      for (const { name, type } of refundTypes.DepositRefundAuthorization) {
        const value = type === "address" ? executor.address : BigInt(a[name]) + 1n;
        await expect(vault.refundDeposit({ ...a, [name]: value }, signatures)).to.be.reverted;
      }
      expect(await token.balanceOf(recipient.address)).to.equal(0n);
    });
    it("refunds only what an allowlisted router recorded for the deposit", async function () {
      const [a, signatures] = await refund();
      await approveRefund(a);
      for (const changed of [{ amount: a.amount + 1n }, { recipient: other.address }, { token: ethers.ZeroAddress }]) {
        await depositRouter.setDepositCommitment(a.depositId, commitment({ ...a, ...changed }));
        await expect(vault.refundDeposit(a, signatures)).to.be.revertedWithCustomError(vault, "InvalidDepositCommitment");
      }
      await depositRouter.setDepositCommitment(a.depositId, ethers.ZeroHash);
      await expect(vault.refundDeposit(a, signatures)).to.be.revertedWithCustomError(vault, "InvalidDepositCommitment");
      await depositRouter.setDepositCommitment(a.depositId, commitment(a));

      await expect(vault.connect(other).setDepositRouter(a.depositRouter, false)).to.be.reverted;
      await expect(vault.connect(policyAdmin).setDepositRouter(a.depositRouter, false))
        .to.emit(vault, "DepositRouterUpdated").withArgs(a.depositRouter, false);
      await expect(vault.refundDeposit(a, signatures)).to.be.revertedWithCustomError(vault, "DepositRouterDisabled");
      await vault.connect(policyAdmin).setDepositRouter(a.depositRouter, true);
      await expect(vault.connect(executor).refundDeposit(a, signatures)).to.changeTokenBalances(token, [vault, recipient], [-100n, 100n]);
    });

    it("protects reserved liquidity and leaves a failed refund retryable", async function () {
      await reserve(await buildAuthorization());
      const args = await refund({ amount: 4950n });
      const digest = await approveRefund(args[0]);
      await expect(vault.refundDeposit(...args)).to.be.revertedWithCustomError(vault, "InsufficientLiquidity");
      expect(await vault.refundedDeposits(await vault.depositRefundId(await depositRouter.getAddress(), 1))).to.equal(false);
      expect(await vault.depositRefundApprovalDeadline(digest)).to.equal(args[0].deadline);
      await token.mint(await vault.getAddress(), 100n);
      await vault.refundDeposit(...args);
      expect(await token.balanceOf(recipient.address)).to.equal(4950n);
    });
    it("returns ETH and respects pause and expiration", async function () {
      await admin.sendTransaction({ to: await vault.getAddress(), value: 1000n });
      const args = await refund({ token: ethers.ZeroAddress });
      await vault.connect(guardian).pause();
      await expect(vault.refundDeposit(...args)).to.be.reverted;
      await vault.connect(unpauser).unpause();
      await approveRefund(args[0]);
      await expect(vault.connect(executor).refundDeposit(...args)).to.changeEtherBalances([vault, recipient], [-100n, 100n]);
      const expired = await refund({ depositId: 2n });
      await approveRefund(expired[0]);
      await time.increaseTo(expired[0].deadline + 1n);
      await expect(vault.refundDeposit(...expired)).to.be.revertedWithCustomError(vault, "AuthorizationExpired");
    });
  });

});
