// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {DeployEarnVaultJA} from '../../script/deploy/DeployEarnVaultJA.s.sol';
import {EarnVaultJA} from '../../src/vaults/earn/EarnVaultJA.sol';
import {EarnVaultUpgradeable} from '../../src/vaults/earn/EarnVaultUpgradeable.sol';
import {PausableUpgradeable} from '@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol';
import {IERC20} from '@openzeppelin/contracts/token/ERC20/IERC20.sol';
import {Test} from 'forge-std/Test.sol';

/// @notice EarnVaultJA deployed by its script on a Soneium mainnet fork: the real USDSC token, the
///         real owner Safe, the live BoostRewardsLib and the keeper the rewards engine already uses.
///         Walks the go-live path: deploy paused, the Safe's go-live batch, daily credits, then a
///         pause that leaves exits and credits working.
/// @dev Opt-in:
///        RUN_SONEIUM_FORK=true forge test --match-path test/fork/EarnVaultJA.soneium.fork.t.sol \
///          --libraries src/vaults/earn/BoostRewardsLib.sol:BoostRewardsLib:0x674894C99714bf7E6Acdd9a73d46c6f9EACe66CE -vv
contract EarnVaultJASoneiumForkTest is Test {
  address constant SHARED_VAULT = 0xFdeB7e9F59cad080D9158ff850Ce79bCf6cdd5f0;
  address constant OWNER_SAFE = 0x3C27038D9906caa5D68355B1800625EAcaCd93dA;
  address constant TREASURY_SAFE = 0x5e41066D55ED832f9E3d9e747DaF352Cf29391Ef;
  address constant KMS_KEEPER = 0x86bE13a26d548FA5407Ee3E5a8321B4E1019333C;

  DeployEarnVaultJA script;
  DeployEarnVaultJA.Config cfg;
  EarnVaultJA vault;
  IERC20 usdsc;
  address alice = makeAddr('alice');
  address bob = makeAddr('bob');

  function setUp() public {
    if (!vm.envOr('RUN_SONEIUM_FORK', false)) {
      vm.skip(true);
      return;
    }
    vm.createSelectFork(vm.envOr('SONEIUM_RPC_URL', string('https://rpc.soneium.org')));
    usdsc = IERC20(EarnVaultUpgradeable(payable(SHARED_VAULT)).asset());
    script = new DeployEarnVaultJA();
    cfg = DeployEarnVaultJA.Config({
      usdsc: address(usdsc), safe: OWNER_SAFE, treasury: TREASURY_SAFE, boostKeeper: KMS_KEEPER
    });
    vault = script.deploy(cfg, address(script));
    script.verifyDeployed(cfg, vault, address(script)); // includes the live-library link check

    deal(address(usdsc), alice, 20_000e6);
    deal(address(usdsc), bob, 1000e6);
    vm.prank(alice);
    usdsc.approve(address(vault), type(uint256).max);
    vm.prank(bob);
    usdsc.approve(address(vault), type(uint256).max);
  }

  function test_Fork_GoLivePath() public {
    // Before go-live: deposits closed
    vm.prank(alice);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    vault.deposit(1000e6);

    // Go-live: one Safe batch
    vm.startPrank(OWNER_SAFE);
    vault.setPauser(OWNER_SAFE);
    vault.unpause();
    vm.stopPrank();
    script.verifyLive(cfg, vault);

    vm.prank(alice);
    vault.deposit(10_000e6);
    vm.prank(bob);
    vault.deposit(500e6);

    // Day 1 and day 2 Lock Rewards from the keeper the engine already uses
    _credit(1, alice, 2.5e6, bob, 0.5e6);
    _credit(2, alice, 2.5e6, bob, 0.5e6);
    assertEq(vault.principal(alice), 10_005e6);
    assertEq(vault.principal(bob), 501e6);
    assertEq(vault.globalIndex(), 1e27);

    // Kill switch: deposits stop, exits and credits keep working
    vm.prank(OWNER_SAFE);
    vault.pause();
    vm.prank(bob);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    vault.deposit(1e6);
    _credit(3, alice, 2.5e6, bob, 0.5e6);

    uint256 before = usdsc.balanceOf(bob);
    vm.prank(bob);
    vault.withdrawAll();
    assertEq(usdsc.balanceOf(bob), before + 501.5e6);

    vm.prank(alice);
    vault.withdraw(5000e6);
    assertEq(vault.principal(alice), 5007.5e6);
    assertGe(usdsc.balanceOf(address(vault)), vault.claimReserve());
  }

  function _credit(uint256 cycle, address u1, uint256 a1, address u2, uint256 a2) internal {
    deal(address(usdsc), KMS_KEEPER, usdsc.balanceOf(KMS_KEEPER) + a1 + a2);
    vm.prank(KMS_KEEPER);
    usdsc.transfer(address(vault), a1 + a2);
    address[] memory users = new address[](2);
    uint256[] memory amounts = new uint256[](2);
    (users[0], users[1]) = (u1, u2);
    (amounts[0], amounts[1]) = (a1, a2);
    vm.prank(KMS_KEEPER);
    vault.onBoostCredit(cycle, users, amounts);
  }
}
