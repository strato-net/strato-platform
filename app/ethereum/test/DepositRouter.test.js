const { expect } = require("chai");
const { ethers, upgrades } = require("hardhat");

describe("DepositRouter", function () {
  async function deployFixture() {
    const [owner, safe, user] = await ethers.getSigners();
    const token = await (await ethers.getContractFactory("MockDepositToken")).deploy();
    const permit2 = await (await ethers.getContractFactory("MockPermit2")).deploy();
    const router = await upgrades.deployProxy(
      await ethers.getContractFactory("DepositRouter"),
      [await permit2.getAddress(), safe.address, owner.address],
      { kind: "uups" }
    );
    const targetStratoToken = ethers.Wallet.createRandom().address;
    const amount = ethers.parseEther("100");

    await router.setPermitted(await token.getAddress(), true);
    await router.setRoutePermitted(await token.getAddress(), targetStratoToken, true);
    await token.mint(user.address, amount * 2n);
    await token.connect(user).approve(await permit2.getAddress(), amount * 2n);

    return { router, token, safe, user, targetStratoToken, amount };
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
    const { router, token, safe, user, targetStratoToken, amount } =
      await deployFixture();
    const deadline = (await ethers.provider.getBlock("latest")).timestamp + 3600;

    const actionReceipt = await (
      await router.connect(user).depositWithAction(
        await token.getAddress(),
        amount,
        user.address,
        targetStratoToken,
        2,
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
    expect(await token.balanceOf(safe.address)).to.equal(amount);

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
    expect(await router.version()).to.equal("3.0.1");
  });

  it("disabling one route in a batch keeps the token's other routes, permit and minimum", async function () {
    const { router, token, targetStratoToken, amount } = await deployFixture();
    const tokenAddress = await token.getAddress();
    const otherTarget = ethers.Wallet.createRandom().address;
    const min = ethers.parseEther("5");

    await router.batchUpdateTokens([tokenAddress], [min], [true], [otherTarget]);
    expect((await router.tokenConfig(tokenAddress)).min).to.equal(min);
    expect(await router.canDeposit(tokenAddress, amount, otherTarget)).to.equal(true);

    await router.batchUpdateTokens([tokenAddress], [0], [false], [otherTarget]);

    const config = await router.tokenConfig(tokenAddress);
    expect(config.isPermitted).to.equal(true);
    expect(config.min).to.equal(min);
    expect(await router.routePermitted(tokenAddress, otherTarget)).to.equal(false);
    expect(await router.canDeposit(tokenAddress, amount, otherTarget)).to.equal(false);
    expect(await router.canDeposit(tokenAddress, amount, targetStratoToken)).to.equal(true);
  });
});
