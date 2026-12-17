// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {DeployEarnVaultJA} from '../../script/deploy/DeployEarnVaultJA.s.sol';
import {EarnVaultJA} from '../../src/vaults/earn/EarnVaultJA.sol';
import {MockUSDSC} from '../mocks/MockUSDSC.sol';
import {PausableUpgradeable} from '@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol';
import {ProxyAdmin} from '@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol';
import {ITransparentUpgradeableProxy} from '@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol';
import {Test} from 'forge-std/Test.sol';

/// @dev Stand-in for the Safe: the script requires the Safe address to hold code
contract SafeStub {}

/// @notice Drives DeployEarnVaultJA end to end: deploy, on-chain checks, the Safe taking ownership,
///         and an upgrade through the 24h timelock. The script contract is the deployer here (in
///         production the broadcaster account is).
contract DeployEarnVaultJAScriptTest is Test {
  DeployEarnVaultJA script;
  DeployEarnVaultJA.Config cfg;
  DeployEarnVaultJA.Deployment d;
  MockUSDSC usdsc;
  address safe;
  address keeper = makeAddr('keeper');
  address treasury = makeAddr('treasury');
  address alice = makeAddr('alice');

  function setUp() public {
    script = new DeployEarnVaultJA();
    usdsc = new MockUSDSC();
    safe = address(new SafeStub());
    cfg = DeployEarnVaultJA.Config({
      usdsc: address(usdsc),
      safe: safe,
      treasury: treasury,
      boostKeeper: keeper,
      maxBoostPerBatch: 100e6,
      timelockDelay: 1 days,
      pauseAtDeploy: true
    });
    d = script.deploy(cfg, address(script));
  }

  function test_Deploy_PassesAllChecks() public view {
    script.verify(cfg, d, address(script));
  }

  function test_Deploy_DepositsPausedUntilGoLive() public {
    usdsc.mint(alice, 10e6);
    vm.startPrank(alice);
    usdsc.approve(address(d.vault), 10e6);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    d.vault.deposit(10e6);
    vm.stopPrank();

    vm.prank(safe);
    d.vault.unpause();
    vm.prank(alice);
    d.vault.deposit(10e6);
    assertEq(d.vault.principal(alice), 10e6);
  }

  function test_Deploy_SafeAcceptsOwnership() public {
    vm.prank(safe);
    d.vault.acceptOwnership();
    assertEq(d.vault.owner(), safe);
    vm.prank(safe);
    d.vault.setBlacklisted(alice, true);
    assertTrue(d.vault.isBlacklisted(alice));
  }

  function test_Deploy_DeployerKeepsNoRole() public {
    vm.prank(safe);
    d.vault.acceptOwnership();
    vm.startPrank(address(script));
    vm.expectRevert();
    d.vault.unpause();
    vm.expectRevert();
    d.vault.setBlacklisted(alice, true);
    vm.expectRevert();
    d.proxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(address(d.vault)), address(1), '');
    vm.stopPrank();
  }

  function test_Upgrade_OnlyThroughTheTimelockAfter24h() public {
    address newImpl = address(new EarnVaultJA());
    bytes memory call =
      abi.encodeCall(ProxyAdmin.upgradeAndCall, (ITransparentUpgradeableProxy(address(d.vault)), newImpl, bytes('')));

    // The Safe cannot upgrade directly
    vm.prank(safe);
    vm.expectRevert();
    d.proxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(address(d.vault)), newImpl, '');

    vm.prank(safe);
    d.timelock.schedule(address(d.proxyAdmin), 0, call, bytes32(0), bytes32(0), 1 days);

    vm.warp(block.timestamp + 1 days - 1);
    vm.prank(safe);
    vm.expectRevert();
    d.timelock.execute(address(d.proxyAdmin), 0, call, bytes32(0), bytes32(0));

    vm.warp(block.timestamp + 1);
    vm.prank(safe);
    d.timelock.execute(address(d.proxyAdmin), 0, call, bytes32(0), bytes32(0));
    bytes32 implSlot = bytes32(uint256(keccak256('eip1967.proxy.implementation')) - 1);
    assertEq(address(uint160(uint256(vm.load(address(d.vault), implSlot)))), newImpl);
  }

  function test_Upgrade_OnlyTheSafeCanSchedule() public {
    vm.prank(alice);
    vm.expectRevert();
    d.timelock.schedule(address(d.proxyAdmin), 0, '', bytes32(0), bytes32(0), 1 days);
  }

  function test_Deploy_RejectsShortTimelock() public {
    cfg.timelockDelay = 1 days - 1;
    vm.expectRevert('TIMELOCK_DELAY below 24h');
    script.deploy(cfg, address(script));
  }

  function test_Deploy_RejectsSafeWithoutCode() public {
    cfg.safe = makeAddr('eoa');
    vm.expectRevert('SAFE_ADDRESS not a contract');
    script.deploy(cfg, address(script));
  }
}
