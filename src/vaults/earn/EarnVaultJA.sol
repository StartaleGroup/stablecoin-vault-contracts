// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {EarnVaultUpgradeable} from './EarnVaultUpgradeable.sol';
import {EarnVaultV2} from './EarnVaultV2.sol';

/// @title EarnVaultJA
/// @notice EarnVaultV2 for the Japan App ("v2 (fixed rewards)" vault). One behaviour differs from
///         EarnVaultV2: pause stops new deposits only. Withdrawals, claims and reward credits keep
///         working while paused, so users can always exit and an earned reward is always paid.
/// @dev Everything else is EarnVaultV2, inherited unchanged: storage layout, accounting, the
///      reward-credit path (onBoostCredit), blacklist, surplus sweep, events and initializers.
/// @dev How the pause scope changes: every pausable entry point in EarnVaultUpgradeable and
///      EarnVaultV2 uses OpenZeppelin's whenNotPaused modifier, which calls _requireNotPaused().
///      This contract overrides _requireNotPaused() to let four entry points through while paused,
///      matched on the external call's selector (msg.sig): withdraw(), withdrawAll(), claim() and
///      onBoostCredit(). All other entry points that were pausable in EarnVaultV2 stay pausable -
///      deposit(), depositWithPermit(), depositWithAuthorization(), compound(), compoundMany() and
///      onBoostReward() - and pause() still reverts when already paused.
///      msg.sig is the selector the proxy received (delegatecall keeps the calldata), and none of
///      the four exempt functions calls another pausable function, so the selector check covers
///      exactly those four calls.
/// @dev Because credits keep working while paused, pause does not stop the boost keeper. To stop
///      credits, the owner points the keeper elsewhere with setBoostKeeper(). This replaces the
///      "halt credits via pause()" note on EarnVaultV2.onBoostCredit for this vault.
/// @dev Intended configuration (no code involved): the yield redistributor is a dead address with no
///      code, so no M0 yield ever reaches this vault, the yield index never moves and the snapshot
///      deposit window never engages; boostRewardKeeper is a dead address, so the
///      principal-proportional onBoostReward() is never called. Rewards arrive only through
///      onBoostCredit(), which adds each amount to the user's principal.
/// @dev Deployment: a TransparentUpgradeableProxy constructed with initialize(), then
///      ProxyAdmin.upgradeAndCall to this same implementation with initializeV2() - see
///      EarnVaultV2.initializeV2 for why the two steps are separate.
contract EarnVaultJA is EarnVaultV2 {
  /// @notice Get version info
  function getVersion() external pure override returns (string memory) {
    return 'EarnVaultJA';
  }

  /// @dev Pause applies to every whenNotPaused entry point except the four exits/credits below
  function _requireNotPaused() internal view override {
    bytes4 sig = msg.sig;
    if (
      sig == EarnVaultUpgradeable.withdraw.selector || sig == EarnVaultV2.withdrawAll.selector
        || sig == EarnVaultUpgradeable.claim.selector || sig == EarnVaultV2.onBoostCredit.selector
    ) return;
    super._requireNotPaused();
  }
}
