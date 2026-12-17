const { expect } = require("chai");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { ethers, upgrades } = require("hardhat");
const {
  verifyFromManifest,
} = require("../scripts/scanTokenConfig");

describe("ExternalAssetDepositRouter", function () {
  async function deployFixture() {
    const [owner, vault, user, replacementVault] = await ethers.getSigners();
    const token = await (await ethers.getContractFactory("MockDepositToken")).deploy();
    const permit2 = await (await ethers.getContractFactory("MockPermit2")).deploy();
    const router = await upgrades.deployProxy(
      await ethers.getContractFactory("ExternalAssetDepositRouter"),
      [await permit2.getAddress(), vault.address, owner.address],
      { kind: "uups" }
    );
    const targetStratoToken = ethers.Wallet.createRandom().address;
    const amount = ethers.parseEther("100");

    await router.setPermitted(await token.getAddress(), true);
    await router.setRoutePermitted(await token.getAddress(), targetStratoToken, true);
    await token.mint(user.address, amount * 2n);
    await token.connect(user).approve(await permit2.getAddress(), amount * 2n);

    return {
      owner,
      router,
      token,
      vault,
      user,
      replacementVault,
      targetStratoToken,
      amount,
    };
  }

  function routerEvents(router, receipt) {
    return receipt.logs
      .map((log) => {
        try {
          return router.interface.parseLog(log);
        } catch {
          return null;
        }
      })
      .filter(Boolean);
  }

  it("emits only the action event and shares the deposit counter", async function () {
    const { router, token, vault, user, targetStratoToken, amount } =
      await deployFixture();
    const deadline = (await ethers.provider.getBlock("latest")).timestamp + 3600;

    const actionReceipt = await (
      await router.connect(user).depositWithAction(
        await token.getAddress(),
        amount,
        user.address,
        targetStratoToken,
        4,
        ethers.Wallet.createRandom().address,
        1,
        1,
        deadline,
        "0x"
      )
    ).wait();
    const actionEvents = routerEvents(router, actionReceipt);

    expect(actionEvents.map((event) => event.name)).to.deep.equal([
      "DepositRoutedWithAction",
    ]);
    expect(actionEvents[0].args.depositId).to.equal(1);
    expect(await token.balanceOf(vault.address)).to.equal(amount);
    expect(await router.externalBridgeVault()).to.equal(vault.address);

    const standardReceipt = await (
      await router.connect(user).deposit(
        await token.getAddress(),
        amount,
        user.address,
        targetStratoToken,
        2,
        deadline,
        "0x"
      )
    ).wait();
    const standardEvents = routerEvents(router, standardReceipt);

    expect(standardEvents.map((event) => event.name)).to.deep.equal([
      "DepositRouted",
    ]);
    expect(standardEvents[0].args.depositId).to.equal(2);
    const tokenCommitment = await router.depositCommitment(await token.getAddress(), user.address, amount);
    expect(await router.depositCommitments(1)).to.equal(tokenCommitment);
    expect(await router.depositCommitments(2)).to.equal(tokenCommitment);
    expect(await router.depositCommitments(3)).to.equal(ethers.ZeroHash);
    expect(await router.version()).to.equal("1.0.0");
  });

  it("routes ETH with an action intent into the external vault", async function () {
    const { router, vault, user, targetStratoToken } = await deployFixture();
    const amount = ethers.parseEther("1");
    const actionToken = ethers.Wallet.createRandom().address;
    await router.setPermitted(ethers.ZeroAddress, true);
    await router.setRoutePermitted(
      ethers.ZeroAddress,
      targetStratoToken,
      true
    );

    const vaultBalanceBefore = await ethers.provider.getBalance(vault.address);
    const receipt = await (
      await router.connect(user).depositETHWithAction(
        user.address,
        targetStratoToken,
        4,
        actionToken,
        1,
        { value: amount }
      )
    ).wait();
    const events = routerEvents(router, receipt);

    expect(events.map((event) => event.name)).to.deep.equal([
      "DepositRoutedWithAction",
    ]);
    expect(events[0].args.token).to.equal(ethers.ZeroAddress);
    expect(events[0].args.amount).to.equal(amount);
    expect(events[0].args.depositId).to.equal(1);
    expect(events[0].args.action).to.equal(4);
    expect(events[0].args.actionToken).to.equal(actionToken);
    expect(events[0].args.minFinalOut).to.equal(1);
    expect(await ethers.provider.getBalance(vault.address)).to.equal(
      vaultBalanceBefore + amount
    );
    expect(await router.depositCommitments(1)).to.equal(
      await router.depositCommitment(ethers.ZeroAddress, user.address, amount)
    );
  });

  it("rejects invalid action intents before moving custody", async function () {
    const { router, token, vault, user, targetStratoToken, amount } =
      await deployFixture();
    const deadline = (await ethers.provider.getBlock("latest")).timestamp + 3600;
    const actionToken = ethers.Wallet.createRandom().address;
    const tokenAddress = await token.getAddress();

    await expect(
      router.connect(user).depositWithAction(
        tokenAddress,
        amount,
        user.address,
        targetStratoToken,
        3,
        actionToken,
        1,
        1,
        deadline,
        "0x"
      )
    ).to.be.revertedWithCustomError(router, "InvalidAction");
    await expect(
      router.connect(user).depositWithAction(
        tokenAddress,
        amount,
        user.address,
        targetStratoToken,
        4,
        ethers.ZeroAddress,
        1,
        2,
        deadline,
        "0x"
      )
    ).to.be.revertedWithCustomError(router, "InvalidAddress");
    await expect(
      router.connect(user).depositWithAction(
        tokenAddress,
        amount,
        user.address,
        targetStratoToken,
        4,
        actionToken,
        0,
        3,
        deadline,
        "0x"
      )
    ).to.be.revertedWithCustomError(router, "ZeroAmount");
    expect(await token.balanceOf(vault.address)).to.equal(0);
  });

  it("rejects zero and unpermitted STRATO targets", async function () {
    const { router, token, user, amount } = await deployFixture();
    const deadline = (await ethers.provider.getBlock("latest")).timestamp + 3600;
    const tokenAddress = await token.getAddress();

    await expect(
      router.connect(user).deposit(
        tokenAddress,
        amount,
        user.address,
        ethers.ZeroAddress,
        1,
        deadline,
        "0x"
      )
    ).to.be.revertedWithCustomError(router, "InvalidAddress");
    await expect(
      router.connect(user).deposit(
        tokenAddress,
        amount,
        user.address,
        ethers.Wallet.createRandom().address,
        2,
        deadline,
        "0x"
      )
    ).to.be.revertedWithCustomError(router, "NotPermitted");
  });

  it("moves subsequent deposits when governance updates the vault", async function () {
    const {
      router,
      token,
      vault,
      user,
      replacementVault,
      targetStratoToken,
      amount,
    } = await deployFixture();
    const deadline = (await ethers.provider.getBlock("latest")).timestamp + 3600;

    await expect(router.setExternalBridgeVault(replacementVault.address))
      .to.emit(router, "ExternalBridgeVaultUpdated")
      .withArgs(vault.address, replacementVault.address);

    await router.connect(user).deposit(
      await token.getAddress(),
      amount,
      user.address,
      targetStratoToken,
      1,
      deadline,
      "0x"
    );

    expect(await token.balanceOf(vault.address)).to.equal(0);
    expect(await token.balanceOf(replacementVault.address)).to.equal(amount);
  });

  it("verifies deployed configuration against a rollout manifest", async function () {
    const { owner, router, token, vault, targetStratoToken } =
      await deployFixture();
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), "router-scan-"));
    const chainId = Number((await ethers.provider.getNetwork()).chainId);
    const deploymentBlock = (
      await router.deploymentTransaction().wait()
    ).blockNumber;
    const routerAddress = await router.getAddress();
    const tokenAddress = await token.getAddress();
    const bridgeConfigPath = path.join(directory, "bridge.json");
    const vaultConfigPath = path.join(directory, "vault.json");
    const manifestPath = path.join(directory, "manifest.json");
    fs.writeFileSync(
      bridgeConfigPath,
      JSON.stringify({
        chains: [{
          externalChainId: String(chainId),
          lastProcessedBlock: String(deploymentBlock),
        }],
      }),
    );
    fs.writeFileSync(
      vaultConfigPath,
      JSON.stringify({
        chains: [{
          chainId,
          depositRouterAddress: routerAddress,
          safeAddress: owner.address,
          vaultAddress: vault.address,
        }],
      }),
    );
    fs.writeFileSync(
      manifestPath,
      JSON.stringify({
        chainId,
        depositRouterUpdates: [{
          token: tokenAddress,
          targetStratoToken,
          minDepositAmount: "0",
          permitted: true,
        }],
        outputs: { bridgeConfigPath, vaultConfigPath },
      }),
    );
    await router.pause();

    const originalLog = console.log;
    console.log = () => {};
    try {
      const report = await verifyFromManifest(manifestPath);
      expect(report.status).to.equal("PASSED");

      await router.setRoutePermitted(
        tokenAddress,
        ethers.Wallet.createRandom().address,
        true,
      );
      let verificationError;
      try {
        await verifyFromManifest(manifestPath);
      } catch (error) {
        verificationError = error;
      }
      expect(verificationError.message).to.include(
        "ExternalAssetDepositRouter verification failed",
      );
    } finally {
      console.log = originalLog;
    }
  });
  it("rejects an AUTO_ROUTE with no minimum before accepting custody", async function () {
    const { router, vault, user, targetStratoToken } = await deployFixture();
    const before = await ethers.provider.getBalance(vault.address);
    await expect(router.connect(user).depositETHWithAction(user.address, targetStratoToken, 4,
      ethers.Wallet.createRandom().address, 0, { value: 1n })).to.be.revertedWithCustomError(router, "ZeroAmount");
    expect(await ethers.provider.getBalance(vault.address)).to.equal(before);
  });

});
