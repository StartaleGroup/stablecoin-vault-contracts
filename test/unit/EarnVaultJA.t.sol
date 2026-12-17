// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {UsdscToken} from '../../src/coin/UsdscToken.sol';
import {IEarnVaultEventsAndErrors} from '../../src/interfaces/vaults/earn/IEarnVaultEventsAndErrors.sol';
import {EarnVaultJA} from '../../src/vaults/earn/EarnVaultJA.sol';
import {EarnVaultUpgradeable} from '../../src/vaults/earn/EarnVaultUpgradeable.sol';
import {EarnVaultV2} from '../../src/vaults/earn/EarnVaultV2.sol';
import {Initializable} from '@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol';
import {PausableUpgradeable} from '@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol';
import {ProxyAdmin} from '@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol';
import {TransparentUpgradeableProxy} from '@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol';
import {ITransparentUpgradeableProxy} from '@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol';
import {Test, Vm} from 'forge-std/Test.sol';
import {MockM, MockSwapFacility} from 'm-extensions-test/utils/Mocks.sol';

/// @title EarnVaultJA unit tests
/// @notice Deploys EarnVaultJA as in production: TransparentUpgradeableProxy constructed with
///         initialize(), then ProxyAdmin.upgradeAndCall to the same implementation with
///         initializeV2(). Configuration matches the intended mainnet setup: the yield redistributor
///         and the boostRewardKeeper are a dead address with no code, rewards arrive only through
///         onBoostCredit(). Uses this repo's copy of the live USDSC implementation, so the ERC-3009
///         deposit path runs against the real token code.
contract EarnVaultJATest is Test {
  address constant DEAD = 0x000000000000000000000000000000000000dEaD;
  uint256 constant CAP = 100e6; // per-transaction cap agreed with product

  EarnVaultJA vault;
  UsdscToken usdsc;
  MockM mToken;
  MockSwapFacility swapFacility;
  ProxyAdmin proxyAdmin;

  address admin = makeAddr('admin');
  address owner = makeAddr('owner');
  address treasury = makeAddr('treasury');
  address pauser = makeAddr('pauser');
  address keeper = makeAddr('keeper');
  address alice = makeAddr('alice');
  address bob = makeAddr('bob');
  address stranger = makeAddr('stranger');

  uint256 constant PAYER_KEY = 0xA11CE;
  address payer;

  function setUp() public {
    mToken = new MockM();
    swapFacility = new MockSwapFacility();
    UsdscToken usdscImpl = new UsdscToken(address(mToken), address(swapFacility));
    usdsc = UsdscToken(
      address(
        new TransparentUpgradeableProxy(
          address(usdscImpl),
          admin,
          abi.encodeCall(UsdscToken.initialize, ('USDSC', 'USDSC', treasury, admin, admin, admin, admin))
        )
      )
    );

    address impl = address(new EarnVaultJA());
    address proxy = address(
      new TransparentUpgradeableProxy(
        impl,
        admin,
        abi.encodeCall(EarnVaultUpgradeable.initialize, (address(usdsc), owner, DEAD, treasury, pauser, DEAD))
      )
    );
    bytes32 adminSlot = bytes32(uint256(keccak256('eip1967.proxy.admin')) - 1);
    proxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(proxy, adminSlot)))));
    vm.prank(admin);
    proxyAdmin.upgradeAndCall(
      ITransparentUpgradeableProxy(proxy), impl, abi.encodeCall(EarnVaultV2.initializeV2, (keeper, CAP))
    );
    vault = EarnVaultJA(payable(proxy));

    payer = vm.addr(PAYER_KEY);
    _mintUsdsc(alice, 100_000e6);
    _mintUsdsc(bob, 100_000e6);
    _mintUsdsc(payer, 100_000e6);
    _mintUsdsc(keeper, 100_000e6);
    vm.prank(alice);
    usdsc.approve(address(vault), type(uint256).max);
    vm.prank(bob);
    usdsc.approve(address(vault), type(uint256).max);
  }

  // ---------------------------------------------------------------------------------------------
  // Deployment and configuration
  // ---------------------------------------------------------------------------------------------

  function test_Deploy_Configuration() public view {
    assertEq(vault.getVersion(), 'EarnVaultJA');
    assertEq(vault.owner(), owner);
    assertEq(vault.pauser(), pauser);
    assertEq(vault.yieldRedistributor(), DEAD);
    assertEq(vault.boostKeeper(), keeper);
    assertEq(vault.maxBoostPerBatch(), CAP);
    assertEq(vault.globalIndex(), 1e27);
    assertEq(DEAD.code.length, 0);
    (bool locked,) = vault.depositsLocked();
    assertFalse(locked);
    assertFalse(vault.paused());
  }

  function test_Deploy_ImplementationInitializersDisabled() public {
    EarnVaultJA impl = new EarnVaultJA();
    vm.expectRevert(Initializable.InvalidInitialization.selector);
    impl.initialize(address(usdsc), owner, DEAD, treasury, pauser, DEAD);
  }

  function test_Deploy_InitializeV2CannotRunAgain() public {
    address impl = address(new EarnVaultJA());
    vm.prank(admin);
    vm.expectRevert(Initializable.InvalidInitialization.selector);
    proxyAdmin.upgradeAndCall(
      ITransparentUpgradeableProxy(address(vault)), impl, abi.encodeCall(EarnVaultV2.initializeV2, (stranger, 1))
    );
  }

  // ---------------------------------------------------------------------------------------------
  // Pause: stops deposits only
  // ---------------------------------------------------------------------------------------------

  function test_Pause_BlocksDeposit() public {
    _pause();
    vm.prank(alice);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    vault.deposit(1e6);
  }

  function test_Pause_BlocksDepositWithPermit() public {
    _pause();
    vm.prank(alice);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    vault.depositWithPermit(alice, 1e6, block.timestamp, 0, bytes32(0), bytes32(0));
  }

  function test_Pause_BlocksDepositWithAuthorization() public {
    (uint256 va, uint256 vb, bytes32 nonce, bytes memory sig) = _authorize(PAYER_KEY, 1e6);
    _pause();
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    vault.depositWithAuthorization(payer, 1e6, va, vb, nonce, sig);
  }

  function test_Pause_KeepsCompoundAndOnBoostRewardPaused() public {
    _pause();
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    vault.compound(alice);
    address[] memory users = new address[](1);
    users[0] = alice;
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    vault.compoundMany(users);
    vm.prank(DEAD);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    vault.onBoostReward(address(usdsc), 1e6);
  }

  function test_Pause_SecondPauseStillReverts() public {
    _pause();
    vm.prank(pauser);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    vault.pause();
  }

  function test_Pause_WithdrawWorks() public {
    _deposit(alice, 500e6);
    _pause();
    uint256 before = usdsc.balanceOf(alice);
    vm.prank(alice);
    vault.withdraw(200e6);
    assertEq(usdsc.balanceOf(alice), before + 200e6);
    assertEq(vault.principal(alice), 300e6);
  }

  function test_Pause_WithdrawAllWorks() public {
    _deposit(alice, 500e6);
    _credit(1, alice, 10e6);
    _pause();
    uint256 before = usdsc.balanceOf(alice);
    vm.prank(alice);
    vault.withdrawAll();
    assertEq(usdsc.balanceOf(alice), before + 510e6);
    assertEq(vault.principal(alice), 0);
  }

  function test_Pause_ClaimReachesTheVault() public {
    // Nothing is ever claimable in this vault; while paused, claim() must reach the vault's own
    // check (NothingToClaim) instead of being stopped by the pause
    _deposit(alice, 500e6);
    _pause();
    vm.prank(alice);
    vm.expectRevert(IEarnVaultEventsAndErrors.NothingToClaim.selector);
    vault.claim();
  }

  function test_Pause_OnBoostCreditWorks() public {
    _deposit(alice, 500e6);
    _pause();
    _credit(1, alice, 8e6);
    assertEq(vault.principal(alice), 508e6);
  }

  function test_Unpause_RestoresDeposits() public {
    _pause();
    vm.prank(pauser);
    vault.unpause();
    _deposit(alice, 1e6);
    assertEq(vault.principal(alice), 1e6);
  }

  function test_Pause_OnlyPauser() public {
    vm.prank(stranger);
    vm.expectRevert(IEarnVaultEventsAndErrors.NotAuthorizedToPause.selector);
    vault.pause();
    vm.prank(owner);
    vm.expectRevert(IEarnVaultEventsAndErrors.NotAuthorizedToPause.selector);
    vault.pause();
  }

  function test_Pause_OwnerCanReplacePauser() public {
    vm.prank(owner);
    vault.setPauser(stranger);
    vm.prank(stranger);
    vault.pause();
    assertTrue(vault.paused());
  }

  // ---------------------------------------------------------------------------------------------
  // No M0 yield: the dead redistributor never moves the index
  // ---------------------------------------------------------------------------------------------

  function test_NoYield_OnYieldRejectsEveryone() public {
    vm.prank(owner);
    vm.expectRevert(IEarnVaultEventsAndErrors.NotYieldRedistributor.selector);
    vault.onYield(1e6);
    vm.prank(keeper);
    vm.expectRevert(IEarnVaultEventsAndErrors.NotYieldRedistributor.selector);
    vault.onYield(1e6);
  }

  function test_NoYield_NoCompoundingAcrossALifecycle() public {
    vm.recordLogs();
    _deposit(alice, 1000e6);
    _deposit(bob, 50e6);
    _credit(1, alice, 5e6);
    _credit(2, alice, 5e6);
    vm.warp(block.timestamp + 30 days);
    vm.prank(alice);
    vault.withdraw(100e6);
    vm.prank(bob);
    vault.withdrawAll();
    vault.compound(alice);

    Vm.Log[] memory logs = vm.getRecordedLogs();
    for (uint256 i = 0; i < logs.length; i++) {
      assertTrue(logs[i].topics[0] != EarnVaultV2.Compounded.selector, 'no Compounded event');
    }
    assertEq(vault.globalIndex(), 1e27);
    assertEq(vault.pendingYield(alice), 0);
    assertEq(vault.claimable(alice), 0);
    assertEq(vault.principal(alice), 910e6);
    _assertSolvent();
  }

  function test_NoYield_DepositsNeverLocked() public {
    vm.warp(block.timestamp + 365 days);
    (bool locked,) = vault.depositsLocked();
    assertFalse(locked);
    _deposit(alice, 1e6);
  }

  // ---------------------------------------------------------------------------------------------
  // Lock Rewards through onBoostCredit
  // ---------------------------------------------------------------------------------------------

  function test_Credit_AddsToLockedBalanceAndIsWithdrawable() public {
    _deposit(alice, 1000e6);
    _credit(1, alice, 8.8e6);
    assertEq(vault.principal(alice), 1008.8e6);

    uint256 before = usdsc.balanceOf(alice);
    vm.prank(alice);
    vault.withdrawAll();
    assertEq(usdsc.balanceOf(alice), before + 1008.8e6);
    _assertSolvent();
  }

  function test_Credit_OnlyKeeper() public {
    _fund(1e6);
    address[] memory users = new address[](1);
    uint256[] memory amounts = new uint256[](1);
    users[0] = alice;
    amounts[0] = 1e6;
    vm.prank(stranger);
    vm.expectRevert(EarnVaultV2.NotBoostKeeper.selector);
    vault.onBoostCredit(1, users, amounts);
  }

  function test_Credit_NeedsFunding() public {
    address[] memory users = new address[](1);
    uint256[] memory amounts = new uint256[](1);
    users[0] = alice;
    amounts[0] = 1e6;
    vm.prank(keeper);
    vm.expectRevert(IEarnVaultEventsAndErrors.InsufficientFunding.selector);
    vault.onBoostCredit(1, users, amounts);
  }

  function test_Credit_CapEnforcedPerTransaction() public {
    _fund(101e6);
    address[] memory users = new address[](2);
    uint256[] memory amounts = new uint256[](2);
    (users[0], users[1]) = (alice, bob);
    (amounts[0], amounts[1]) = (60e6, 41e6);
    vm.prank(keeper);
    vm.expectRevert(abi.encodeWithSelector(EarnVaultV2.BoostBatchCapExceeded.selector, 101e6, CAP));
    vault.onBoostCredit(1, users, amounts);
  }

  function test_Credit_OverCapDaySplitsIntoTwoTransactions() public {
    // A day above the cap is paid in two transactions under the same cycle; nothing is skipped
    _credit(1, alice, 60e6);
    _credit(1, bob, 41e6);
    assertEq(vault.principal(alice), 60e6);
    assertEq(vault.principal(bob), 41e6);
    assertEq(vault.latestCycleId(), 1);
  }

  function test_Credit_OncePerWalletPerCycle() public {
    _credit(1, alice, 1e6);
    _fund(1e6);
    address[] memory users = new address[](1);
    uint256[] memory amounts = new uint256[](1);
    users[0] = alice;
    amounts[0] = 1e6;
    vm.prank(keeper);
    vm.expectRevert(EarnVaultV2.StaleCycle.selector);
    vault.onBoostCredit(1, users, amounts);
  }

  function test_Credit_CountsTowardTheNextDaysBalance() public {
    _deposit(alice, 999e6);
    _credit(1, alice, 1e6);
    assertEq(vault.principal(alice), 1000e6); // reaches the next band on its own reward
  }

  function test_Credit_BlacklistedWalletSkipped() public {
    vm.prank(owner);
    vault.setBlacklisted(alice, true);
    _fund(1e6);
    address[] memory users = new address[](1);
    uint256[] memory amounts = new uint256[](1);
    users[0] = alice;
    amounts[0] = 1e6;
    vm.prank(keeper);
    vault.onBoostCredit(1, users, amounts);
    assertEq(vault.principal(alice), 0);
  }

  // ---------------------------------------------------------------------------------------------
  // Old principal-proportional boost stays unusable
  // ---------------------------------------------------------------------------------------------

  function test_OnBoostReward_OnlyTheDeadKeeper() public {
    _deposit(alice, 1000e6);
    vm.prank(keeper);
    vm.expectRevert(IEarnVaultEventsAndErrors.NotBoostRewardKeeper.selector);
    vault.onBoostReward(address(usdsc), 1e6);
    vm.prank(owner);
    vm.expectRevert(IEarnVaultEventsAndErrors.NotBoostRewardKeeper.selector);
    vault.onBoostReward(address(usdsc), 1e6);
  }

  // ---------------------------------------------------------------------------------------------
  // Blacklist and deposits (unchanged from EarnVaultV2)
  // ---------------------------------------------------------------------------------------------

  function test_Blacklist_BlocksDepositAndWithdraw() public {
    _deposit(alice, 100e6);
    vm.prank(owner);
    vault.setBlacklisted(alice, true);
    vm.prank(alice);
    vm.expectRevert(IEarnVaultEventsAndErrors.AddressBlacklisted.selector);
    vault.deposit(1e6);
    vm.prank(alice);
    vm.expectRevert(IEarnVaultEventsAndErrors.AddressBlacklisted.selector);
    vault.withdraw(1e6);
    vm.prank(owner);
    vault.setBlacklisted(alice, false);
    vm.prank(alice);
    vault.withdraw(100e6);
  }

  function test_DepositWithAuthorization_WorksWhenUnpaused() public {
    (uint256 va, uint256 vb, bytes32 nonce, bytes memory sig) = _authorize(PAYER_KEY, 250e6);
    vm.prank(stranger);
    vault.depositWithAuthorization(payer, 250e6, va, vb, nonce, sig);
    assertEq(vault.principal(payer), 250e6);
  }

  function test_Blacklist_StillAppliesWhilePaused() public {
    _deposit(alice, 100e6);
    vm.prank(owner);
    vault.setBlacklisted(alice, true);
    _pause();
    vm.prank(alice);
    vm.expectRevert(IEarnVaultEventsAndErrors.AddressBlacklisted.selector);
    vault.withdraw(1e6);
  }

  // ---------------------------------------------------------------------------------------------
  // Pause scope, every state-changing function: exactly the deposit, compound and onBoostReward
  // paths stop with EnforcedPause; nothing else does, paused or not. (pause() itself is covered by
  // test_Pause_SecondPauseStillReverts.)
  // ---------------------------------------------------------------------------------------------

  function test_PauseScope_EveryStateChangingFunction() public {
    (bytes[] memory calls, bool[] memory pausable) = _allStateChangingCalls();
    _assertPauseScope(calls, pausable, false);
    _pause();
    _assertPauseScope(calls, pausable, true);
  }

  function _assertPauseScope(bytes[] memory calls, bool[] memory pausable, bool paused) internal {
    bytes memory enforced = abi.encodeWithSelector(PausableUpgradeable.EnforcedPause.selector);
    for (uint256 i = 0; i < calls.length; i++) {
      uint256 snap = vm.snapshotState();
      vm.prank(stranger);
      (bool ok, bytes memory ret) = address(vault).call(calls[i]);
      bool stoppedByPause = !ok && keccak256(ret) == keccak256(enforced);
      assertEq(stoppedByPause, paused && pausable[i], vm.toString(bytes4(calls[i])));
      vm.revertToState(snap);
    }
  }

  function _allStateChangingCalls() internal view returns (bytes[] memory c, bool[] memory p) {
    c = new bytes[](27);
    p = new bool[](27);
    address[] memory one = new address[](1);
    uint256[] memory amt = new uint256[](1);
    one[0] = alice;
    amt[0] = 1;
    (c[0], p[0]) = (abi.encodeCall(vault.deposit, (1e6)), true);
    (c[1], p[1]) = (abi.encodeCall(vault.depositWithPermit, (alice, 1e6, block.timestamp, 0, 0, 0)), true);
    (c[2], p[2]) = (abi.encodeCall(vault.depositWithAuthorization, (alice, 1e6, 0, 1, 0, '')), true);
    (c[3], p[3]) = (abi.encodeCall(vault.compound, (alice)), true);
    (c[4], p[4]) = (abi.encodeCall(vault.compoundMany, (one)), true);
    (c[5], p[5]) = (abi.encodeCall(vault.onBoostReward, (address(usdsc), 1)), true);
    c[6] = abi.encodeCall(vault.withdraw, (1));
    c[7] = abi.encodeCall(vault.withdrawAll, ());
    c[8] = abi.encodeCall(vault.claim, ());
    c[9] = abi.encodeCall(vault.onBoostCredit, (1, one, amt));
    c[10] = abi.encodeCall(vault.onYield, (1));
    c[11] = abi.encodeCall(vault.unpause, ());
    c[12] = abi.encodeCall(vault.acceptOwnership, ());
    c[13] = abi.encodeCall(vault.transferOwnership, (alice));
    c[14] = abi.encodeCall(vault.initialize, (alice, alice, alice, alice, alice, alice));
    c[15] = abi.encodeCall(vault.initializeV2, (alice, 1));
    c[16] = abi.encodeCall(vault.recoverERC20, (alice, alice, 1));
    c[17] = abi.encodeCall(vault.setBlacklisted, (alice, true));
    c[18] = abi.encodeCall(vault.setBoostKeeper, (alice));
    c[19] = abi.encodeCall(vault.setBoostRewardKeeper, (alice));
    c[20] = abi.encodeCall(vault.setMaxBoostPerBatch, (1));
    c[21] = abi.encodeCall(vault.setPauser, (alice));
    c[22] = abi.encodeCall(vault.setTreasury, (alice));
    c[23] = abi.encodeCall(vault.setYieldRedistributor, (alice));
    c[24] = abi.encodeCall(vault.sweepNative, (payable(alice), 1));
    c[25] = abi.encodeCall(vault.sweepSurplusToTreasury, ());
    c[26] = abi.encodeCall(vault.pause, ());
  }

  // ---------------------------------------------------------------------------------------------
  // Fuzz: pause never traps funds, solvency holds
  // ---------------------------------------------------------------------------------------------

  function testFuzz_PausedExitsAndCredits(uint96 dep, uint96 reward, uint96 out) public {
    uint256 d = bound(uint256(dep), 1, 50_000e6);
    uint256 r = bound(uint256(reward), 1, CAP);
    _deposit(alice, d);
    _pause();
    _credit(1, alice, r);
    uint256 w = bound(uint256(out), 1, d + r);
    vm.prank(alice);
    vault.withdraw(w);
    assertEq(vault.principal(alice), d + r - w);
    _assertSolvent();
    vm.prank(alice);
    if (d + r - w == 0) {
      vm.expectRevert(IEarnVaultEventsAndErrors.ZeroAmount.selector);
    }
    vault.withdrawAll();
    _assertSolvent();
  }

  // ---------------------------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------------------------

  function _pause() internal {
    vm.prank(pauser);
    vault.pause();
  }

  function _deposit(address user, uint256 amount) internal {
    vm.prank(user);
    vault.deposit(amount);
  }

  function _fund(uint256 amount) internal {
    vm.prank(keeper);
    usdsc.transfer(address(vault), amount);
  }

  /// @dev Keeper flow: send the USDSC first, then credit
  function _credit(uint256 cycleId, address user, uint256 amount) internal {
    _fund(amount);
    address[] memory users = new address[](1);
    uint256[] memory amounts = new uint256[](1);
    users[0] = user;
    amounts[0] = amount;
    vm.prank(keeper);
    vault.onBoostCredit(cycleId, users, amounts);
  }

  function _assertSolvent() internal view {
    assertGe(usdsc.balanceOf(address(vault)), vault.claimReserve() + vault.boostClaimReserve(address(usdsc)));
  }

  function _authorize(
    uint256 key,
    uint256 amount
  ) internal view returns (uint256 va, uint256 vb, bytes32 nonce, bytes memory sig) {
    (va, vb, nonce) = (block.timestamp, block.timestamp + 1 hours, keccak256(abi.encode(key, amount)));
    va = va == 0 ? 0 : va - 1;
    bytes32 structHash = keccak256(
      abi.encode(usdsc.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(), vm.addr(key), address(vault), amount, va, vb, nonce)
    );
    (uint8 v, bytes32 r, bytes32 s) =
      vm.sign(key, keccak256(abi.encodePacked('\x19\x01', usdsc.DOMAIN_SEPARATOR(), structHash)));
    sig = abi.encodePacked(r, s, v);
  }

  function _mintUsdsc(address to, uint256 amount) internal {
    deal(address(mToken), address(swapFacility), mToken.balanceOf(address(swapFacility)) + amount);
    vm.prank(address(swapFacility));
    usdsc.wrap(to, amount);
  }
}
