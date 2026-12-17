// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {DeployEarnVaultJA} from '../../script/deploy/DeployEarnVaultJA.s.sol';
import {IEarnVaultEventsAndErrors} from '../../src/interfaces/vaults/earn/IEarnVaultEventsAndErrors.sol';
import {EarnVaultJA} from '../../src/vaults/earn/EarnVaultJA.sol';
import {MockUSDSC} from '../mocks/MockUSDSC.sol';
import {OwnableUpgradeable} from '@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol';
import {PausableUpgradeable} from '@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol';
import {IAccessControl} from '@openzeppelin/contracts/access/IAccessControl.sol';
import {Ownable} from '@openzeppelin/contracts/access/Ownable.sol';
import {TimelockController} from '@openzeppelin/contracts/governance/TimelockController.sol';
import {ProxyAdmin} from '@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol';
import {ITransparentUpgradeableProxy} from '@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol';
import {Test} from 'forge-std/Test.sol';

/// @dev Stand-in for the Safe: the script requires a contract with a multisig threshold
contract SafeStub {
  function getThreshold() external pure returns (uint256) {
    return 3;
  }
}

/// @notice Drives DeployEarnVaultJA end to end: deploy, checks, the Safe's go-live batch, and an
///         upgrade through the 24h timelock. The script contract is the deployer here (in production
///         the broadcaster account is).
contract DeployEarnVaultJAScriptTest is Test {
  bytes32 constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
  bytes32 constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

  DeployEarnVaultJA script;
  DeployEarnVaultJA.Config cfg;
  EarnVaultJA vault;
  ProxyAdmin proxyAdmin;
  TimelockController timelock;
  MockUSDSC usdsc;
  address deployer;
  address safe;
  address keeper = makeAddr('keeper');
  address treasury = makeAddr('treasury');
  address alice = makeAddr('alice');

  function setUp() public {
    script = new DeployEarnVaultJA();
    deployer = address(script);
    usdsc = new MockUSDSC();
    safe = address(new SafeStub());
    cfg = DeployEarnVaultJA.Config({usdsc: address(usdsc), safe: safe, treasury: treasury, boostKeeper: keeper});
    vault = script.deploy(cfg, deployer);
    proxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(address(vault), ADMIN_SLOT)))));
    timelock = TimelockController(payable(proxyAdmin.owner()));
  }

  function test_Deploy_PassesAllChecks() public view {
    script.verifyDeployed(cfg, vault, deployer);
    assertEq(vault.owner(), safe);
    assertEq(vault.pendingOwner(), address(0));
    assertEq(vault.maxBoostPerBatch(), 100e6);
    assertEq(timelock.getMinDelay(), 1 days);
  }

  function test_GoLive_SafeBatchOpensDeposits() public {
    usdsc.mint(alice, 10e6);
    vm.prank(alice);
    usdsc.approve(address(vault), 10e6);
    vm.prank(alice);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    vault.deposit(10e6);

    // The Safe cannot open deposits before it takes the pauser role
    vm.prank(safe);
    vm.expectRevert(IEarnVaultEventsAndErrors.NotAuthorizedToPause.selector);
    vault.unpause();

    _goLive();
    script.verifyLive(cfg, vault);
    vm.prank(alice);
    vault.deposit(10e6);
    assertEq(vault.principal(alice), 10e6);
  }

  function test_Deploy_DeployerHoldsOnlyPauseUntilGoLive() public {
    bytes memory notOwner = abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, deployer);
    vm.startPrank(deployer);
    vm.expectRevert(notOwner);
    vault.setPauser(deployer);
    vm.expectRevert(notOwner);
    vault.setBoostKeeper(deployer);
    vm.expectRevert(notOwner);
    vault.setBlacklisted(alice, true);
    vm.expectRevert(notOwner);
    vault.transferOwnership(deployer);
    vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, deployer));
    proxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(address(vault)), address(1), '');
    vm.expectRevert(
      abi.encodeWithSelector(
        IAccessControl.AccessControlUnauthorizedAccount.selector, deployer, timelock.PROPOSER_ROLE()
      )
    );
    timelock.schedule(address(proxyAdmin), 0, '', bytes32(0), bytes32(0), 1 days);
    vm.stopPrank();

    _goLive();
    vm.prank(deployer);
    vm.expectRevert(IEarnVaultEventsAndErrors.NotAuthorizedToPause.selector);
    vault.pause();
  }

  function test_Check_ReadsEnvAndFollowsGoLive() public {
    vm.setEnv('JA_CHAIN_ID', vm.toString(block.chainid));
    vm.setEnv('JA_USDSC_ADDRESS', vm.toString(address(usdsc)));
    vm.setEnv('JA_SAFE_ADDRESS', vm.toString(safe));
    vm.setEnv('JA_TREASURY_ADDRESS', vm.toString(treasury));
    vm.setEnv('JA_BOOST_KEEPER_ADDRESS', vm.toString(keeper));
    script.check(vault); // before go-live
    _goLive();
    script.check(vault); // after go-live

    vm.setEnv('JA_CHAIN_ID', '1');
    vm.expectRevert('connected to the wrong chain');
    script.check(vault);
  }

  function test_Upgrade_OnlyThroughTheTimelockAfter24h() public {
    address newImpl = address(new EarnVaultJA());
    bytes memory call =
      abi.encodeCall(ProxyAdmin.upgradeAndCall, (ITransparentUpgradeableProxy(address(vault)), newImpl, bytes('')));

    vm.prank(safe);
    vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, safe));
    proxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(address(vault)), newImpl, '');

    vm.prank(safe);
    timelock.schedule(address(proxyAdmin), 0, call, bytes32(0), bytes32(0), 1 days);
    bytes32 id = timelock.hashOperation(address(proxyAdmin), 0, call, bytes32(0), bytes32(0));

    vm.warp(block.timestamp + 1 days - 1);
    vm.prank(safe);
    vm.expectRevert(
      abi.encodeWithSelector(
        TimelockController.TimelockUnexpectedOperationState.selector,
        id,
        bytes32(1 << uint8(TimelockController.OperationState.Ready))
      )
    );
    timelock.execute(address(proxyAdmin), 0, call, bytes32(0), bytes32(0));

    vm.warp(block.timestamp + 1);
    vm.prank(safe);
    timelock.execute(address(proxyAdmin), 0, call, bytes32(0), bytes32(0));
    assertEq(address(uint160(uint256(vm.load(address(vault), IMPL_SLOT)))), newImpl);
  }

  function test_Upgrade_OnlyTheSafeCanSchedule() public {
    bytes32 proposer = timelock.PROPOSER_ROLE();
    vm.prank(alice);
    vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, proposer));
    timelock.schedule(address(proxyAdmin), 0, '', bytes32(0), bytes32(0), 1 days);
  }

  function test_Deploy_RejectsSafeWithoutCode() public {
    cfg.safe = makeAddr('eoa');
    vm.expectRevert('JA_SAFE_ADDRESS not a contract');
    script.deploy(cfg, deployer);
  }

  function test_Deploy_RejectsAContractThatIsNotASafe() public {
    cfg.safe = address(usdsc);
    vm.expectRevert();
    script.deploy(cfg, deployer);
  }

  function _goLive() internal {
    vm.startPrank(safe);
    vault.setPauser(safe);
    vault.unpause();
    vm.stopPrank();
  }
}
