const { expect } = require("chai");
const { ethers, upgrades } = require("hardhat");

describe("StratoNativeRepresentationBridge", function () {
  let admin;
  let user;
  let stratoRecipient;
  let attestationSigner;
  let quorumSigner;
  let otherSigner;
  let mintExecutor;
  let bridge;
  let token;
  let stratoToken;
  let mintExecutorRole;
  const sourceChainId = 2001n;
  const sourceWithdrawalId = 17n;
  let sourceBridge;

  const attestationTypes = {
    NativeMintAttestationV2: [
      { name: "sourceChainId", type: "uint256" },
      { name: "sourceBridge", type: "address" },
      { name: "destinationChainId", type: "uint256" },
      { name: "destinationBridge", type: "address" },
      { name: "sourceWithdrawalId", type: "uint256" },
      { name: "stratoToken", type: "address" },
      { name: "representationToken", type: "address" },
      { name: "recipient", type: "address" },
      { name: "amount", type: "uint256" },
      { name: "notBefore", type: "uint256" },
      { name: "deadline", type: "uint256" },
      { name: "useInstantPath", type: "bool" },
      { name: "signerSetVersion", type: "uint256" },
    ],
  };

  async function buildAttestation(overrides = {}) {
    const network = await ethers.provider.getNetwork();
    const block = await ethers.provider.getBlock("latest");

    return {
      sourceChainId,
      sourceBridge,
      destinationChainId: network.chainId,
      destinationBridge: await bridge.getAddress(),
      sourceWithdrawalId,
      stratoToken,
      representationToken: await token.getAddress(),
      recipient: user.address,
      amount: 250n,
      notBefore: BigInt(block.timestamp),
      deadline: BigInt(block.timestamp + 1800),
      useInstantPath: false,
      signerSetVersion: await bridge.signerSetVersion(),
      ...overrides,
    };
  }

  async function signAttestation(signer, attestation) {
    const network = await ethers.provider.getNetwork();
    const signatures = await Promise.all([signer, quorumSigner].map(async (currentSigner) => ({
      signer: currentSigner.address.toLowerCase(),
      signature: await currentSigner.signTypedData(
      {
        name: "StratoNativeRepresentationBridge",
        version: "1",
        chainId: network.chainId,
        verifyingContract: await bridge.getAddress(),
      },
      attestationTypes,
      attestation,
      ),
    })));
    return signatures
      .sort((a, b) => a.signer.localeCompare(b.signer))
      .map(({ signature }) => signature);
  }

  async function mintWithAttestation(overrides = {}) {
    const attestation = await buildAttestation(overrides);
    const signature = await signAttestation(attestationSigner, attestation);
    await bridge.connect(admin).mintRepresentationWithAttestationV2(attestation, signature);
    return attestation;
  }

  it("preserves the pre-solver proxy storage layout", async function () {
    await upgrades.validateUpgrade(
      await ethers.getContractFactory("StratoNativeRepresentationBridgeLegacy"),
      await ethers.getContractFactory("StratoNativeRepresentationBridge"),
      { kind: "uups" },
    );
  });

  it("does not expose solver or fee-bearing redemption entry points", async function () {
    for (const name of ["fillWithdrawal", "announceWithdrawal", "initializeFastPath",
      "setFeeConfig", "setAnnouncementConfig", "requestRedemptionWithFee"]) {
      expect(bridge.interface.getFunction(name), name).to.equal(null);
    }
    const solver = new ethers.Interface([
      "function requestRedemptionWithFee(address,uint256,address,uint256)",
    ]);
    const balance = await token.balanceOf(user.address);
    await expect(user.sendTransaction({
      to: await bridge.getAddress(),
      data: solver.encodeFunctionData("requestRedemptionWithFee",
        [await token.getAddress(), 1n, user.address, 0n]),
    })).to.be.reverted;
    expect(await token.balanceOf(user.address)).to.equal(balance);
  });

  beforeEach(async function () {
    [admin, user, stratoRecipient, attestationSigner, otherSigner, mintExecutor, quorumSigner] =
      await ethers.getSigners();

    const Token = await ethers.getContractFactory("StratoNativeRepresentationToken");
    token = await upgrades.deployProxy(
      Token,
      ["Wrapped STRATO", "wSTRATO", admin.address],
      { initializer: "initialize" },
    );
    await token.waitForDeployment();

    const Bridge = await ethers.getContractFactory("StratoNativeRepresentationBridge");
    bridge = await upgrades.deployProxy(Bridge, [admin.address], {
      initializer: "initialize",
    });
    await bridge.waitForDeployment();

    const bridgeRole = await token.BRIDGE_ROLE();

    await token.grantRole(bridgeRole, await bridge.getAddress());
    await token.setTransferEndpoint(await bridge.getAddress(), true);

    stratoToken = ethers.Wallet.createRandom().address;
    sourceBridge = ethers.Wallet.createRandom().address;
    await bridge.setTokenMapping(stratoToken, await token.getAddress());
    await bridge.setSourceBridge(sourceChainId, sourceBridge, true);
    await bridge.setAttestationSigner(attestationSigner.address, true);
    await bridge.setAttestationSigner(quorumSigner.address, true);
    await bridge.setAttestationThreshold(2);
    await bridge.setMintPolicy(await token.getAddress(), 10n ** 30n, 10n ** 24n);
    expect(await bridge.hasRole(await bridge.MINT_CANCELLER_ROLE(), admin.address)).to.equal(true);

    mintExecutorRole = ethers.id("MINT_EXECUTOR_ROLE");
    await bridge.grantRole(mintExecutorRole, mintExecutor.address);
  });

  it("permanently cancels a mint identity even while paused and rejects old and renewed signatures", async function () {
    const attestation = await buildAttestation();
    const signature = await signAttestation(attestationSigner, attestation);

    await expect(
      bridge.connect(user).cancelMint(sourceChainId, sourceBridge, sourceWithdrawalId),
    ).to.be.reverted;
    await bridge.setMintPaused(true);
    await bridge.cancelMint(sourceChainId, sourceBridge, sourceWithdrawalId);
    await bridge.setMintPaused(false);

    await expect(
      bridge.connect(admin).mintRepresentationWithAttestationV2(attestation, signature),
    ).to.be.revertedWithCustomError(bridge, "DuplicateMint");
    await expect(mintWithAttestation()).to.be.revertedWithCustomError(
      bridge,
      "DuplicateMint",
    );

    await bridge.cancelMint(sourceChainId, sourceBridge, sourceWithdrawalId);
    expect(await token.balanceOf(user.address)).to.equal(0);
    await mintWithAttestation({ sourceWithdrawalId: sourceWithdrawalId + 1n });
    await bridge.setSourceBridge(sourceChainId + 1n, sourceBridge, true);
    await mintWithAttestation({ sourceChainId: sourceChainId + 1n });
    expect(await token.balanceOf(user.address)).to.equal(500);
  });

  it("does not certify cancellation after a mint already executed", async function () {
    await mintWithAttestation();
    await expect(
      bridge.cancelMint(sourceChainId, sourceBridge, sourceWithdrawalId),
    ).to.be.revertedWithCustomError(bridge, "DuplicateMint");
    const mintId = ethers.keccak256(
      ethers.AbiCoder.defaultAbiCoder().encode(
        ["uint256", "address", "uint256"],
        [sourceChainId, sourceBridge, sourceWithdrawalId],
      ),
    );
    expect(await bridge.canceledMints(mintId)).to.equal(false);
    expect(await token.balanceOf(user.address)).to.equal(250);
  });

  it("mints representation tokens with a valid STRATO withdrawal attestation", async function () {
    const attestation = await buildAttestation();
    const signature = await signAttestation(attestationSigner, attestation);

    await expect(
      bridge.connect(admin).mintRepresentationWithAttestationV2(attestation, signature),
    )
      .to.emit(bridge, "RepresentationMinted")
      .withArgs(
        sourceChainId,
        sourceBridge,
        sourceWithdrawalId,
        stratoToken,
        await token.getAddress(),
        user.address,
        250n,
        ethers.keccak256(
          ethers.AbiCoder.defaultAbiCoder().encode(
            ["uint256", "address", "uint256"],
            [sourceChainId, sourceBridge, sourceWithdrawalId],
          ),
        ),
      );

    expect(await token.balanceOf(user.address)).to.equal(250n);
    expect(await token.transfersEnabled()).to.equal(false);
  });

  it("requires a two-signer quorum and invalidates attestations after signer rotation", async function () {
    await expect(bridge.setAttestationThreshold(1))
      .to.be.revertedWithCustomError(bridge, "InvalidAttestationThreshold");

    const attestation = await buildAttestation();
    const signatures = await signAttestation(attestationSigner, attestation);
    await bridge.setAttestationSigner(stratoRecipient.address, true);

    await expect(
      bridge
        .connect(admin)
        .mintRepresentationWithAttestationV2(attestation, signatures),
    ).to.be.revertedWithCustomError(bridge, "InvalidAttestation");
  });

  it("grants the mint-executor role to the initial bridge admin", async function () {
    expect(mintExecutorRole).to.equal(ethers.id("MINT_EXECUTOR_ROLE"));
    expect(await bridge.hasRole(mintExecutorRole, admin.address)).to.equal(true);
    expect(await bridge.getRoleAdmin(mintExecutorRole)).to.equal(ethers.ZeroHash);
  });

  it("grants refund approval only to the initial bridge admin", async function () {
    expect(
      await bridge.hasRole(await bridge.REFUND_APPROVER_ROLE(), admin.address),
    ).to.equal(true);
    expect(
      await bridge.hasRole(await bridge.REFUND_APPROVER_ROLE(), user.address),
    ).to.equal(false);
  });

  it("rejects a validly signed attestation submitted by the attestation signer", async function () {
    const attestation = await buildAttestation();
    const signature = await signAttestation(attestationSigner, attestation);

    await expect(
      bridge.connect(attestationSigner).mintRepresentationWithAttestationV2(attestation, signature),
    )
      .to.be.revertedWithCustomError(bridge, "AccessControlUnauthorizedAccount")
      .withArgs(attestationSigner.address, ethers.ZeroHash);

    expect(await token.totalSupply()).to.equal(0n);
  });

  it("rejects a validly signed manual attestation submitted by a non-admin", async function () {
    const attestation = await buildAttestation();
    const signature = await signAttestation(attestationSigner, attestation);

    await expect(
      bridge.connect(user).mintRepresentationWithAttestationV2(attestation, signature),
    )
      .to.be.revertedWithCustomError(bridge, "AccessControlUnauthorizedAccount")
      .withArgs(user.address, ethers.ZeroHash);

    expect(await token.totalSupply()).to.equal(0n);
  });

  it("does not let an attestation signer grant itself the mint-executor role", async function () {
    await expect(
      bridge
        .connect(attestationSigner)
        .grantRole(mintExecutorRole, attestationSigner.address),
    )
      .to.be.revertedWithCustomError(bridge, "AccessControlUnauthorizedAccount")
      .withArgs(attestationSigner.address, ethers.ZeroHash);
  });

  it("does not let the instant executor submit a manual V2 mint", async function () {
    const attestation = await buildAttestation();
    const signature = await signAttestation(attestationSigner, attestation);

    await expect(
      bridge.connect(mintExecutor).mintRepresentationWithAttestationV2(attestation, signature),
    )
      .to.be.revertedWithCustomError(bridge, "AccessControlUnauthorizedAccount")
      .withArgs(mintExecutor.address, ethers.ZeroHash);
    expect(await token.totalSupply()).to.equal(0n);
  });

  it("still requires valid attestation signatures from the bridge admin", async function () {
    const attestation = await buildAttestation();
    const signature = await signAttestation(mintExecutor, attestation);

    await expect(
      bridge.connect(admin).mintRepresentationWithAttestationV2(attestation, signature),
    ).to.be.revertedWithCustomError(bridge, "BadAttestationSignatures");
  });

  it("blocks holder transfers until transfers are enabled", async function () {
    await mintWithAttestation({ amount: 100n });

    await expect(
      token.connect(user).transfer(otherSigner.address, 1n),
    ).to.be.revertedWithCustomError(token, "TransfersDisabled");

    await expect(token.setTransfersEnabled(true))
      .to.emit(token, "TransfersEnabledUpdated")
      .withArgs(true);

    await token.connect(user).transfer(otherSigner.address, 1n);
    expect(await token.balanceOf(otherSigner.address)).to.equal(1n);
  });

  it("rejects attested mints from an untrusted signer", async function () {
    const attestation = await buildAttestation();
    const signature = await signAttestation(otherSigner, attestation);

    await expect(
      bridge.connect(admin).mintRepresentationWithAttestationV2(attestation, signature),
    ).to.be.revertedWithCustomError(bridge, "BadAttestationSignatures");
  });

  it("rejects expired native mint attestations", async function () {
    const block = await ethers.provider.getBlock("latest");
    const attestation = await buildAttestation({
      deadline: BigInt(block.timestamp - 1),
    });
    const signature = await signAttestation(attestationSigner, attestation);

    await expect(
      bridge.connect(admin).mintRepresentationWithAttestationV2(attestation, signature),
    ).to.be.revertedWithCustomError(bridge, "AttestationExpired");
  });

  it("rejects native mint attestations before the STRATO review window ends", async function () {
    const block = await ethers.provider.getBlock("latest");
    const attestation = await buildAttestation({
      notBefore: BigInt(block.timestamp + 3600),
      deadline: BigInt(block.timestamp + 7200),
    });
    const signature = await signAttestation(attestationSigner, attestation);

    await expect(
      bridge.connect(admin).mintRepresentationWithAttestationV2(attestation, signature),
    ).to.be.revertedWithCustomError(bridge, "AttestationNotReady");
  });

  it("rejects native mint attestations with validity beyond the contract limit", async function () {
    const block = await ethers.provider.getBlock("latest");
    const attestation = await buildAttestation({
      notBefore: BigInt(block.timestamp),
      deadline: BigInt(block.timestamp) + 7n * 24n * 60n * 60n + 1n,
    });
    const signature = await signAttestation(attestationSigner, attestation);

    await expect(
      bridge.connect(admin).mintRepresentationWithAttestationV2(attestation, signature),
    ).to.be.revertedWithCustomError(bridge, "InvalidAttestation");
  });

  it("emits an event when max attestation validity changes", async function () {
    await expect(bridge.setMaxAttestationValiditySeconds(3600n))
      .to.emit(bridge, "MaxAttestationValidityUpdated")
      .withArgs(7n * 24n * 60n * 60n, 3600n);

    expect(await bridge.maxAttestationValiditySeconds()).to.equal(3600n);
  });

  it("limits instant mint attestations to thirty minutes while manual mints keep the configured limit", async function () {
    const block = await ethers.provider.getBlock("latest");
    const window = { notBefore: BigInt(block.timestamp), deadline: BigInt(block.timestamp) + 1801n };
    const instant = await buildAttestation({ ...window, useInstantPath: true });
    await expect(
      bridge.connect(mintExecutor).mintRepresentationWithAttestationV2(instant, await signAttestation(attestationSigner, instant)),
    ).to.be.revertedWithCustomError(bridge, "InvalidAttestation");
    const manual = await buildAttestation(window);
    await bridge.connect(admin).mintRepresentationWithAttestationV2(manual, await signAttestation(attestationSigner, manual));
    const allowed = await buildAttestation({
      notBefore: window.notBefore,
      deadline: window.notBefore + 1800n,
      useInstantPath: true,
      sourceWithdrawalId: sourceWithdrawalId + 1n,
    });
    await bridge.connect(mintExecutor).mintRepresentationWithAttestationV2(allowed, await signAttestation(attestationSigner, allowed));
    expect(await token.balanceOf(user.address)).to.equal(500);

    await bridge.setMaxAttestationValiditySeconds(600n);
    const shorter = await buildAttestation({
      notBefore: window.notBefore,
      deadline: window.notBefore + 601n,
      useInstantPath: true,
      sourceWithdrawalId: sourceWithdrawalId + 2n,
    });
    await expect(
      bridge.connect(mintExecutor).mintRepresentationWithAttestationV2(shorter, await signAttestation(attestationSigner, shorter)),
    ).to.be.revertedWithCustomError(bridge, "InvalidAttestation");
  });

  it("mints only for an allowlisted source bridge", async function () {
    const other = ethers.Wallet.createRandom().address;
    await expect(bridge.connect(user).setSourceBridge(sourceChainId, other, true))
      .to.be.revertedWithCustomError(bridge, "AccessControlUnauthorizedAccount");
    await expect(bridge.setSourceBridge(sourceChainId, ethers.ZeroAddress, true))
      .to.be.revertedWithCustomError(bridge, "InvalidAttestation");
    await expect(mintWithAttestation({ sourceBridge: other }))
      .to.be.revertedWithCustomError(bridge, "SourceBridgeDisabled");
    await expect(bridge.setSourceBridge(sourceChainId, other, true))
      .to.emit(bridge, "SourceBridgeUpdated").withArgs(sourceChainId, other, true);
    await mintWithAttestation({ sourceBridge: other });
    await bridge.setSourceBridge(sourceChainId, sourceBridge, false);
    await expect(mintWithAttestation({ sourceWithdrawalId: sourceWithdrawalId + 1n }))
      .to.be.revertedWithCustomError(bridge, "SourceBridgeDisabled");
  });

  it("rejects native mint attestations bound to another destination bridge", async function () {
    const attestation = await buildAttestation({
      destinationBridge: ethers.Wallet.createRandom().address,
    });
    const signature = await signAttestation(attestationSigner, attestation);

    await expect(
      bridge.connect(admin).mintRepresentationWithAttestationV2(attestation, signature),
    ).to.be.revertedWithCustomError(bridge, "InvalidAttestation");
  });

  it("rejects duplicate attested mints for the same STRATO withdrawal id", async function () {
    const attestation = await buildAttestation();
    const signature = await signAttestation(attestationSigner, attestation);

    await bridge.connect(admin).mintRepresentationWithAttestationV2(attestation, signature);

    await expect(
      bridge.connect(admin).mintRepresentationWithAttestationV2(attestation, signature),
    ).to.be.revertedWithCustomError(bridge, "DuplicateMint");
  });

  it("rate limits mints per representation token and refills over time", async function () {
    await bridge.setMintPolicy(await token.getAddress(), 300n, 1n);
    await mintWithAttestation();
    const held = await buildAttestation({ sourceWithdrawalId: sourceWithdrawalId + 1n });
    const signatures = await signAttestation(attestationSigner, held);
    await expect(
      bridge.connect(admin).mintRepresentationWithAttestationV2(held, signatures),
    ).to.be.revertedWithCustomError(bridge, "MintLimitExceeded");

    await bridge.setMintPolicy(await token.getAddress(), 300n, 1n);
    await expect(
      bridge.connect(admin).mintRepresentationWithAttestationV2(held, signatures),
    ).to.be.revertedWithCustomError(bridge, "MintLimitExceeded");

    await ethers.provider.send("evm_increaseTime", [200]);
    await bridge.connect(admin).mintRepresentationWithAttestationV2(held, signatures);
    expect(await token.totalSupply()).to.equal(500n);
  });

  it("does not mint for a representation token without a mint policy", async function () {
    const Bridge = await ethers.getContractFactory("StratoNativeRepresentationBridge");
    const fresh = await upgrades.deployProxy(Bridge, [admin.address], { initializer: "initialize" });
    await expect(fresh.connect(user).setMintPolicy(await token.getAddress(), 300n, 1n))
      .to.be.revertedWithCustomError(fresh, "AccessControlUnauthorizedAccount");
    await expect(fresh.setMintPolicy(await token.getAddress(), 300n, 301n))
      .to.be.revertedWithCustomError(fresh, "InvalidMintPolicy");
    await token.grantRole(await token.BRIDGE_ROLE(), await fresh.getAddress());
    await fresh.setTokenMapping(stratoToken, await token.getAddress());
    await fresh.setSourceBridge(sourceChainId, sourceBridge, true);
    await fresh.setAttestationSigner(attestationSigner.address, true);
    await fresh.setAttestationSigner(quorumSigner.address, true);
    await fresh.setAttestationThreshold(2);
    const original = bridge;
    bridge = fresh;
    try {
      const attestation = await buildAttestation();
      const signatures = await signAttestation(attestationSigner, attestation);
      await expect(
        fresh.connect(admin).mintRepresentationWithAttestationV2(attestation, signatures),
      ).to.be.revertedWithCustomError(fresh, "MintLimitExceeded");
    } finally {
      bridge = original;
    }
  });

  it("redeems by pulling user tokens into the bridge, burning them, and emitting the redemption event", async function () {
    await mintWithAttestation();
    await token.connect(user).approve(await bridge.getAddress(), 200n);

    await expect(
      bridge
        .connect(user)
        .requestRedemption(await token.getAddress(), 200n, stratoRecipient.address),
    )
      .to.emit(bridge, "RedemptionRequested")
      .withArgs(await token.getAddress(), 200n, user.address, stratoRecipient.address, 1n);

    expect(await token.balanceOf(user.address)).to.equal(50n);
    expect(await token.balanceOf(await bridge.getAddress())).to.equal(0n);
    expect(await token.totalSupply()).to.equal(50n);
    expect(await bridge.redemptionId()).to.equal(1n);
    expect(await bridge.redemptionCommitments(1n)).to.equal(
      await bridge.redemptionCommitment(await token.getAddress(), user.address, 200n),
    );
  });

  it("rejects a redemption below the token minimum on both redemption paths", async function () {
    await mintWithAttestation();
    const tokenAddress = await token.getAddress();
    await token.connect(user).approve(await bridge.getAddress(), 200n);

    await expect(
      bridge.connect(user).setMinRedemptionAmount(tokenAddress, 100n),
    ).to.be.revertedWithCustomError(bridge, "AccessControlUnauthorizedAccount");
    await expect(
      bridge.connect(admin).setMinRedemptionAmount(user.address, 100n),
    ).to.be.revertedWithCustomError(bridge, "TokenNotMapped");
    await expect(bridge.connect(admin).setMinRedemptionAmount(tokenAddress, 100n))
      .to.emit(bridge, "MinRedemptionAmountUpdated")
      .withArgs(tokenAddress, 100n);

    await expect(
      bridge.connect(user).requestRedemption(tokenAddress, 99n, stratoRecipient.address),
    ).to.be.revertedWithCustomError(bridge, "BelowMinimumRedemption");
    await expect(
      bridge.connect(user).requestRedemptionWithRoute(tokenAddress, 99n, stratoRecipient.address, user.address, 1n),
    ).to.be.revertedWithCustomError(bridge, "BelowMinimumRedemption");
    await expect(
      bridge.connect(user).requestRedemption(tokenAddress, 100n, stratoRecipient.address),
    ).to.emit(bridge, "RedemptionRequested");
  });

  it("burns a routed redemption and commits the recipient, output and minimum in one event", async function () {
    await mintWithAttestation();
    await token.connect(user).approve(await bridge.getAddress(), 100n);
    const output = ethers.Wallet.createRandom().address;

    await expect(
      bridge
        .connect(user)
        .requestRedemptionWithRoute(
          await token.getAddress(),
          100n,
          stratoRecipient.address,
          output,
          95n,
        ),
    )
      .to.emit(bridge, "RedemptionRequestedWithRoute")
      .withArgs(
        await token.getAddress(),
        100n,
        user.address,
        stratoRecipient.address,
        1n,
        output,
        95n,
      )
      .and.not.to.emit(bridge, "RedemptionRequested");

    expect(await token.balanceOf(user.address)).to.equal(150n);
    expect(await token.totalSupply()).to.equal(150n);
    expect(await bridge.version()).to.equal("1.2.0");
  });

  it("rejects invalid routed intent without burning and shares IDs with plain redemptions", async function () {
    await mintWithAttestation();
    await token.connect(user).approve(await bridge.getAddress(), 250n);
    const output = ethers.Wallet.createRandom().address;

    await expect(
      bridge
        .connect(user)
        .requestRedemptionWithRoute(
          await token.getAddress(),
          100n,
          stratoRecipient.address,
          ethers.ZeroAddress,
          95n,
        ),
    ).to.be.revertedWithCustomError(bridge, "InvalidAddress");
    await expect(
      bridge
        .connect(user)
        .requestRedemptionWithRoute(
          await token.getAddress(),
          100n,
          stratoRecipient.address,
          output,
          0n,
        ),
    ).to.be.revertedWithCustomError(bridge, "ZeroAmount");

    expect(await token.balanceOf(user.address)).to.equal(250n);
    await bridge
      .connect(user)
      .requestRedemption(await token.getAddress(), 100n, stratoRecipient.address);
    await expect(
      bridge
        .connect(user)
        .requestRedemptionWithRoute(
          await token.getAddress(),
          100n,
          stratoRecipient.address,
          output,
          95n,
        ),
    )
      .to.emit(bridge, "RedemptionRequestedWithRoute")
      .withArgs(
        await token.getAddress(),
        100n,
        user.address,
        stratoRecipient.address,
        2n,
        output,
        95n,
      );
  });

  it("allows redemption transfers to the bridge while peer transfers are disabled", async function () {
    await mintWithAttestation({ amount: 100n });
    await token.connect(user).approve(await bridge.getAddress(), 100n);

    await expect(
      token.connect(user).transfer(otherSigner.address, 1n),
    ).to.be.revertedWithCustomError(token, "TransfersDisabled");

    await expect(
      bridge
        .connect(user)
        .requestRedemption(await token.getAddress(), 100n, stratoRecipient.address),
    ).to.emit(bridge, "RedemptionRequested");
  });

  it("does not let a bridge-role holder burn another user's balance directly", async function () {
    const bridgeRole = await token.BRIDGE_ROLE();

    await mintWithAttestation({ amount: 100n });
    await token.grantRole(bridgeRole, otherSigner.address);

    await expect(token.connect(otherSigner).burn(100n)).to.be.reverted;
    expect(await token.balanceOf(user.address)).to.equal(100n);
    expect(await token.totalSupply()).to.equal(100n);
  });

  it("rejects redemptions for unmapped representation tokens", async function () {
    const Token = await ethers.getContractFactory("StratoNativeRepresentationToken");
    const unmappedToken = await upgrades.deployProxy(
      Token,
      ["Unmapped", "UNM", admin.address],
      { initializer: "initialize" },
    );
    await unmappedToken.waitForDeployment();

    const bridgeRole = await unmappedToken.BRIDGE_ROLE();
    await unmappedToken.grantRole(bridgeRole, await bridge.getAddress());
    await unmappedToken.grantRole(bridgeRole, admin.address);
    await unmappedToken.connect(admin).mint(user.address, 10n);
    await unmappedToken.connect(user).approve(await bridge.getAddress(), 10n);

    await expect(
      bridge
        .connect(user)
        .requestRedemption(await unmappedToken.getAddress(), 10n, stratoRecipient.address),
    ).to.be.revertedWithCustomError(bridge, "TokenNotMapped");
  });

  it("rejects redemptions when the route is disabled", async function () {
    await mintWithAttestation({ amount: 100n });
    await token.connect(user).approve(await bridge.getAddress(), 100n);
    await bridge.disableTokenMapping(stratoToken);

    await expect(
      bridge
        .connect(user)
        .requestRedemption(await token.getAddress(), 100n, stratoRecipient.address),
    ).to.be.revertedWithCustomError(bridge, "RouteDisabled");

    expect(await token.balanceOf(user.address)).to.equal(100n);
    expect(await token.totalSupply()).to.equal(100n);
  });

  it("allows mapping admin to re-enable a disabled route", async function () {
    await mintWithAttestation({ amount: 100n });
    await token.connect(user).approve(await bridge.getAddress(), 100n);

    await expect(bridge.disableTokenMapping(stratoToken))
      .to.emit(bridge, "TokenMappingDisabled")
      .withArgs(stratoToken, await token.getAddress());
    expect(await bridge.routeActive(stratoToken)).to.equal(false);

    await expect(bridge.enableTokenMapping(stratoToken))
      .to.emit(bridge, "TokenMappingEnabled")
      .withArgs(stratoToken, await token.getAddress());
    expect(await bridge.routeActive(stratoToken)).to.equal(true);

    await expect(
      bridge
        .connect(user)
        .requestRedemption(await token.getAddress(), 100n, stratoRecipient.address),
    ).to.emit(bridge, "RedemptionRequested");
  });

  it("does not allow silent remapping of a live route", async function () {
    const Token = await ethers.getContractFactory("StratoNativeRepresentationToken");
    const replacementToken = await upgrades.deployProxy(
      Token,
      ["Wrapped STRATO V2", "wSTRATO2", admin.address],
      { initializer: "initialize" },
    );
    await replacementToken.waitForDeployment();

    await expect(
      bridge.setTokenMapping(stratoToken, await replacementToken.getAddress()),
    ).to.be.revertedWithCustomError(bridge, "ExistingTokenMapping");
  });

  it("only migrates mappings while paused and after legacy supply is cleared", async function () {
    const Token = await ethers.getContractFactory("StratoNativeRepresentationToken");
    const replacementToken = await upgrades.deployProxy(
      Token,
      ["Wrapped STRATO V2", "wSTRATO2", admin.address],
      { initializer: "initialize" },
    );
    await replacementToken.waitForDeployment();

    await mintWithAttestation({ amount: 1n });

    await expect(
      bridge.migrateTokenMapping(stratoToken, await replacementToken.getAddress(), false),
    ).to.be.reverted;

    await token.connect(user).approve(await bridge.getAddress(), 1n);
    await bridge
      .connect(user)
      .requestRedemption(await token.getAddress(), 1n, stratoRecipient.address);

    await bridge.pause();
    await bridge.migrateTokenMapping(stratoToken, await replacementToken.getAddress(), true);

    expect(await bridge.stratoToRepresentation(stratoToken)).to.equal(
      await replacementToken.getAddress(),
    );
    expect(await bridge.routeFrozen(stratoToken)).to.equal(true);
  });

  describe("redemption refunds", function () {
    const refundTypes = {
      RedemptionRefund: [
        { name: "sourceChainId", type: "uint256" },
        { name: "sourceBridge", type: "address" },
        { name: "destinationChainId", type: "uint256" },
        { name: "destinationBridge", type: "address" },
        { name: "redemptionId", type: "uint256" },
        { name: "representationToken", type: "address" },
        { name: "recipient", type: "address" },
        { name: "amount", type: "uint256" },
        { name: "deadline", type: "uint256" },
        { name: "signerSetVersion", type: "uint256" },
      ],
    };

    async function signRefund(refund) {
      const signatures = await Promise.all(
        [attestationSigner, quorumSigner].map(async (signer) => ({
          signer: signer.address.toLowerCase(),
          signature: await signer.signTypedData(
            {
              name: "StratoNativeRepresentationBridge",
              version: "1",
              chainId: refund.destinationChainId,
              verifyingContract: await bridge.getAddress(),
            },
            refundTypes,
            refund,
          ),
        })),
      );
      return signatures
        .sort((a, b) => a.signer.localeCompare(b.signer))
        .map(({ signature }) => signature);
    }

    async function buildRefund(approve = true) {
      await mintWithAttestation();
      await token.connect(user).approve(await bridge.getAddress(), 200n);
      await bridge
        .connect(user)
        .requestRedemption(await token.getAddress(), 200n, stratoRecipient.address);
      const refund = {
        ...(await buildAttestation()),
        redemptionId: 1n,
        amount: 200n,
      };
      const signatures = await signRefund(refund);
      if (approve) {
        const digest = await bridge.redemptionRefundReviewDigest(refund);
        await bridge.approveRedemptionRefund(digest, refund.deadline);
      }
      return [refund, signatures];
    }

    it("refunds only for an allowlisted source bridge", async function () {
      const args = await buildRefund();
      await bridge.setSourceBridge(sourceChainId, sourceBridge, false);
      await expect(bridge.connect(mintExecutor).refundRedemption(...args))
        .to.be.revertedWithCustomError(bridge, "SourceBridgeDisabled");
      await bridge.setSourceBridge(sourceChainId, sourceBridge, true);
      await bridge.connect(mintExecutor).refundRedemption(...args);
    });

    it("requires and consumes an exact Safe approval", async function () {
      const args = await buildRefund(false);
      await expect(
        bridge.connect(mintExecutor).refundRedemption(...args),
      ).to.be.revertedWithCustomError(
        bridge,
        "RedemptionRefundApprovalRequired",
      );

      const digest = await bridge.redemptionRefundReviewDigest(args[0]);
      await expect(bridge.connect(user).approveRedemptionRefund(digest, args[0].deadline))
        .to.be.revertedWithCustomError(bridge, "AccessControlUnauthorizedAccount");
      await bridge.approveRedemptionRefund(digest, args[0].deadline);
      await bridge.revokeRedemptionRefundApproval(digest);
      await expect(
        bridge.connect(mintExecutor).refundRedemption(...args),
      ).to.be.revertedWithCustomError(
        bridge,
        "RedemptionRefundApprovalRequired",
      );
      await bridge.approveRedemptionRefund(digest, args[0].deadline);
      await bridge.connect(mintExecutor).refundRedemption(...args);
      expect(await bridge.redemptionRefundApprovalDeadline(digest)).to.equal(0n);
    });

    it("rejects a Safe-approved and quorum-signed refund that does not match the stored burn", async function () {
      const [refund] = await buildRefund(false);
      const forged = { ...refund, amount: 201n };
      const signatures = await signRefund(forged);
      const digest = await bridge.redemptionRefundReviewDigest(forged);
      await bridge.approveRedemptionRefund(digest, forged.deadline);
      await expect(
        bridge.connect(mintExecutor).refundRedemption(forged, signatures),
      ).to.be.revertedWithCustomError(bridge, "InvalidRedemptionCommitment");
      expect(await bridge.refundedRedemptions(1n)).to.equal(false);
    });

    it("restores burned representations exactly once without consuming an outbound mint", async function () {
      const args = await buildRefund();
      expect(await token.totalSupply()).to.equal(50n);
      await expect(bridge.connect(mintExecutor).refundRedemption(...args))
        .to.emit(bridge, "RedemptionRefunded")
        .withArgs(1n, await token.getAddress(), user.address, 200n);
      expect(await token.totalSupply()).to.equal(250n);
      expect(await token.balanceOf(user.address)).to.equal(250n);
      await expect(
        bridge.connect(mintExecutor).refundRedemption(...args),
      ).to.be.revertedWithCustomError(bridge, "DuplicateMint");
    });

    it("counts refunds against the mint policy", async function () {
      await bridge.setMintPolicy(await token.getAddress(), 300n, 1n);
      const args = await buildRefund();
      await expect(
        bridge.connect(mintExecutor).refundRedemption(...args),
      ).to.be.revertedWithCustomError(bridge, "MintLimitExceeded");
      expect(await bridge.refundedRedemptions(1)).to.equal(false);
      await ethers.provider.send("evm_increaseTime", [200]);
      await bridge.connect(mintExecutor).refundRedemption(...args);
      expect(await token.totalSupply()).to.equal(250n);
    });

    it("requires the mint executor and binds every refund field to the signatures", async function () {
      const [refund, signatures] = await buildRefund();
      await expect(
        bridge.connect(user).refundRedemption(refund, signatures),
      ).to.be.revertedWithCustomError(bridge, "AccessControlUnauthorizedAccount");
      await expect(bridge.connect(mintExecutor).refundRedemption(refund, [])).to.be.reverted;

      for (const { name, type } of refundTypes.RedemptionRefund) {
        const value =
          type === "address" ? otherSigner.address : BigInt(refund[name]) + 1n;
        await expect(
          bridge
            .connect(mintExecutor)
            .refundRedemption({ ...refund, [name]: value }, signatures),
        ).to.be.reverted;
      }

      expect(await token.totalSupply()).to.equal(50n);
      expect(await bridge.refundedRedemptions(1)).to.equal(false);
    });

    it("does not mint while paused or after a refund expires", async function () {
      const args = await buildRefund();
      await bridge.pause();
      await expect(bridge.connect(mintExecutor).refundRedemption(...args)).to.be.reverted;
      await bridge.unpause();
      await ethers.provider.send("evm_setNextBlockTimestamp", [
        Number(args[0].deadline) + 1,
      ]);
      await expect(
        bridge.connect(mintExecutor).refundRedemption(...args),
      ).to.be.revertedWithCustomError(bridge, "AttestationExpired");
      expect(await token.totalSupply()).to.equal(50n);
    });
  });
});
