// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {DeployEarnVaultJA} from '../../script/deploy/DeployEarnVaultJA.s.sol';
import {EarnVaultUpgradeable} from '../../src/vaults/earn/EarnVaultUpgradeable.sol';
import {PausableUpgradeable} from '@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {Test} from 'forge-std/Test.sol';

/// @notice EarnVaultJA deployed by its script on a Soneium mainnet fork: the real USDSC token, the
///         real owner Safe and the keeper the rewards engine already uses. Walks the go-live path:
///         deploy paused, the Safe takes ownership, unpause at go-live, daily credits, then a pause
///         that leaves exits and credits working.
contract EarnVaultJASoneiumForkTest is Test {
  address constant SHARED_VAULT = 0xFdeB7e9F59cad080D9158ff850Ce79bCf6cdd5f0;
  address constant OWNER_SAFE = 0x3C27038D9906caa5D68355B1800625EAcaCd93dA;
  address constant TREASURY_SAFE = 0x5e41066D55ED832f9E3d9e747DaF352Cf29391Ef;
  address constant KMS_KEEPER = 0x86bE13a26d548FA5407Ee3E5a8321B4E1019333C;

  DeployEarnVaultJA script;
  DeployEarnVaultJA.Config cfg;
  DeployEarnVaultJA.Deployment d;
  IERC20 usdsc;
  address alice = makeAddr('alice');
  address bob = makeAddr('bob');

  function setUp() public {
    vm.createSelectFork(vm.envOr('SONEIUM_RPC_URL', string('https://rpc.soneium.org')));
    usdsc = IERC20(EarnVaultUpgradeable(payable(SHARED_VAULT)).asset());
    script = new DeployEarnVaultJA();
    cfg = DeployEarnVaultJA.Config({
      usdsc: address(usdsc),
      safe: OWNER_SAFE,
      treasury: TREASURY_SAFE,
      boostKeeper: KMS_KEEPER,
      maxBoostPerBatch: 100e6,
      timelockDelay: 1 days,
      pauseAtDeploy: true
    });
    d = script.deploy(cfg, address(script));
    script.verify(cfg, d, address(script));

    deal(address(usdsc), alice, 20_000e6);
    deal(address(usdsc), bob, 1000e6);
    vm.prank(alice);
    usdsc.approve(address(d.vault), type(uint256).max);
    vm.prank(bob);
    usdsc.approve(address(d.vault), type(uint256).max);
  }

  function test_Fork_GoLivePath() public {
    // Before go-live: deposits closed
    vm.prank(alice);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    d.vault.deposit(1000e6);

    // The Safe takes ownership and opens deposits at go-live
    vm.startPrank(OWNER_SAFE);
    d.vault.acceptOwnership();
    d.vault.unpause();
    vm.stopPrank();
    assertEq(d.vault.owner(), OWNER_SAFE);

    vm.prank(alice);
    d.vault.deposit(10_000e6);
    vm.prank(bob);
    d.vault.deposit(500e6);

    // Day 1 and day 2 Lock Rewards from the keeper the engine already uses
    _credit(1, alice, 2.5e6, bob, 0.5e6);
    _credit(2, alice, 2.5e6, bob, 0.5e6);
    assertEq(d.vault.principal(alice), 10_005e6);
    assertEq(d.vault.principal(bob), 501e6);
    assertEq(d.vault.globalIndex(), 1e27);

    // Kill switch: deposits stop, exits and credits keep working
    vm.prank(OWNER_SAFE);
    d.vault.pause();
    vm.prank(bob);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    d.vault.deposit(1e6);
    _credit(3, alice, 2.5e6, bob, 0.5e6);

    uint256 before = usdsc.balanceOf(bob);
    vm.prank(bob);
    d.vault.withdrawAll();
    assertEq(usdsc.balanceOf(bob), before + 501.5e6);

    vm.prank(alice);
    d.vault.withdraw(5000e6);
    assertEq(d.vault.principal(alice), 5007.5e6);
    assertGe(usdsc.balanceOf(address(d.vault)), d.vault.claimReserve());
  }

  function test_Fork_SharedVaultUntouched() public view {
    // Deploying the JA vault changes nothing on the shared vault
    assertTrue(d.vault.yieldRedistributor() != EarnVaultUpgradeable(payable(SHARED_VAULT)).yieldRedistributor());
    assertTrue(address(d.vault) != SHARED_VAULT);
  }

  function _credit(uint256 cycle, address u1, uint256 a1, address u2, uint256 a2) internal {
    deal(address(usdsc), KMS_KEEPER, usdsc.balanceOf(KMS_KEEPER) + a1 + a2);
    vm.prank(KMS_KEEPER);
    usdsc.transfer(address(d.vault), a1 + a2);
    address[] memory users = new address[](2);
    uint256[] memory amounts = new uint256[](2);
    (users[0], users[1]) = (u1, u2);
    (amounts[0], amounts[1]) = (a1, a2);
    vm.prank(KMS_KEEPER);
    d.vault.onBoostCredit(cycle, users, amounts);
  }
}
