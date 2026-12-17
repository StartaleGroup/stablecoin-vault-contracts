// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.30;

import {EarnVaultJA} from '../../src/vaults/earn/EarnVaultJA.sol';
import {EarnVaultUpgradeable} from '../../src/vaults/earn/EarnVaultUpgradeable.sol';
import {EarnVaultV2} from '../../src/vaults/earn/EarnVaultV2.sol';
import {TimelockController} from '@openzeppelin/contracts/governance/TimelockController.sol';
import {ProxyAdmin} from '@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol';
import {
  ITransparentUpgradeableProxy,
  TransparentUpgradeableProxy
} from '@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol';
import {Script, console} from 'forge-std/Script.sol';

/// @title DeployEarnVaultJA
/// @notice Deploys the JA App vault ("v2 (fixed rewards)"): EarnVaultJA behind a
///         TransparentUpgradeableProxy, with its ProxyAdmin owned by a TimelockController.
/// @dev One broadcast, in this order:
///      1. TimelockController(minDelay, proposers = [Safe], executors = [Safe], admin = none).
///      2. EarnVaultJA implementation.
///      3. Proxy constructed with initialize(): owner and pauser = the broadcaster for now, yield
///         redistributor and boostRewardKeeper = DEAD (no code), so no M0 yield and no
///         principal-proportional boost ever reach this vault. The ProxyAdmin is owned by the
///         broadcaster for now.
///      4. ProxyAdmin.upgradeAndCall(proxy, same implementation, initializeV2(keeper, cap)).
///      5. pause() if PAUSE_AT_DEPLOY (default true): deposits closed until go-live.
///      6. setPauser(Safe), transferOwnership(Safe) - the Safe must then call acceptOwnership().
///      7. ProxyAdmin.transferOwnership(timelock): every later upgrade waits minDelay.
///      Then every setting is checked on chain.
/// @dev The broadcaster comes from the command line (`--account <keystore>` or `--ledger`), never
///      from the environment.
/// @dev After this script: the Safe calls acceptOwnership() on the vault, then checks owner().
contract DeployEarnVaultJA is Script {
  address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
  bytes32 internal constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
  bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

  struct Config {
    address usdsc;
    address safe; // vault owner (after acceptOwnership), pauser, timelock proposer and executor
    address treasury;
    address boostKeeper; // calls onBoostCredit
    uint256 maxBoostPerBatch; // USDSC (6 decimals) per onBoostCredit call
    uint256 timelockDelay; // seconds
    bool pauseAtDeploy;
  }

  struct Deployment {
    TimelockController timelock;
    EarnVaultJA implementation;
    EarnVaultJA vault;
    ProxyAdmin proxyAdmin;
  }

  function loadConfig() public view returns (Config memory c) {
    c.usdsc = vm.envAddress('USDSC_ADDRESS');
    c.safe = vm.envAddress('SAFE_ADDRESS');
    c.treasury = vm.envAddress('TREASURY_ADDRESS');
    c.boostKeeper = vm.envAddress('BOOST_KEEPER_ADDRESS');
    c.maxBoostPerBatch = vm.envOr('MAX_BOOST_PER_BATCH', uint256(100e6));
    c.timelockDelay = vm.envOr('TIMELOCK_DELAY', uint256(1 days));
    c.pauseAtDeploy = vm.envOr('PAUSE_AT_DEPLOY', true);
  }

  function run() public returns (Deployment memory d) {
    Config memory c = loadConfig();
    _requireConfig(c);
    _logConfig(c);

    vm.startBroadcast();
    (, address deployer,) = vm.readCallers();
    console.log('Deployer:', deployer);
    d = deploy(c, deployer);
    vm.stopBroadcast();

    verify(c, d, deployer);
    _logDeployment(d);
  }

  /// @dev Called by run() inside the broadcast; `deployer` must be the account that sends the
  ///      transactions (it temporarily owns the vault and the ProxyAdmin)
  function deploy(Config memory c, address deployer) public returns (Deployment memory d) {
    _requireConfig(c);

    address[] memory safeList = new address[](1);
    safeList[0] = c.safe;
    d.timelock = new TimelockController(c.timelockDelay, safeList, safeList, address(0));

    d.implementation = new EarnVaultJA();
    bytes memory initData =
      abi.encodeCall(EarnVaultUpgradeable.initialize, (c.usdsc, deployer, DEAD, c.treasury, deployer, DEAD));
    address proxy = address(new TransparentUpgradeableProxy(address(d.implementation), deployer, initData));
    d.vault = EarnVaultJA(payable(proxy));
    d.proxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(proxy, ADMIN_SLOT)))));

    d.proxyAdmin
      .upgradeAndCall(
        ITransparentUpgradeableProxy(proxy),
        address(d.implementation),
        abi.encodeCall(EarnVaultV2.initializeV2, (c.boostKeeper, c.maxBoostPerBatch))
      );

    if (c.pauseAtDeploy) d.vault.pause();
    d.vault.setPauser(c.safe);
    d.vault.transferOwnership(c.safe);
    d.proxyAdmin.transferOwnership(address(d.timelock));
  }

  /// @notice Checks every setting on chain; reverts with the first mismatch
  function verify(Config memory c, Deployment memory d, address deployer) public view {
    EarnVaultJA v = d.vault;
    require(keccak256(bytes(v.getVersion())) == keccak256('EarnVaultJA'), 'version');
    require(_slotAddress(address(v), IMPL_SLOT) == address(d.implementation), 'implementation slot');
    require(_slotAddress(address(v), ADMIN_SLOT) == address(d.proxyAdmin), 'admin slot');
    require(d.proxyAdmin.owner() == address(d.timelock), 'ProxyAdmin owner is not the timelock');

    require(d.timelock.getMinDelay() == c.timelockDelay, 'timelock delay');
    require(d.timelock.hasRole(d.timelock.PROPOSER_ROLE(), c.safe), 'Safe is not proposer');
    require(d.timelock.hasRole(d.timelock.EXECUTOR_ROLE(), c.safe), 'Safe is not executor');
    require(d.timelock.hasRole(d.timelock.CANCELLER_ROLE(), c.safe), 'Safe is not canceller');
    require(!d.timelock.hasRole(d.timelock.DEFAULT_ADMIN_ROLE(), deployer), 'deployer is timelock admin');
    require(!d.timelock.hasRole(d.timelock.PROPOSER_ROLE(), deployer), 'deployer is proposer');

    require(v.asset() == c.usdsc, 'asset');
    require(v.owner() == deployer && v.pendingOwner() == c.safe, 'ownership not pending to the Safe');
    require(v.pauser() == c.safe, 'pauser');
    require(v.paused() == c.pauseAtDeploy, 'paused state');
    require(v.treasury() == c.treasury, 'treasury');
    require(v.yieldRedistributor() == DEAD && DEAD.code.length == 0, 'redistributor must be the no-code DEAD');
    require(v.boostKeeper() == c.boostKeeper, 'boost keeper');
    require(v.maxBoostPerBatch() == c.maxBoostPerBatch, 'per-batch cap');
    require(v.globalIndex() == 1e27, 'global index');
    require(v.totalPrincipal() == 0 && v.claimReserve() == 0, 'not empty');
    (bool locked,) = v.depositsLocked();
    require(!locked, 'deposits locked');
    console.log('All deployment checks passed');
  }

  function _requireConfig(Config memory c) internal view {
    require(c.usdsc != address(0) && c.usdsc.code.length > 0, 'USDSC_ADDRESS not a contract');
    require(c.safe != address(0) && c.safe.code.length > 0, 'SAFE_ADDRESS not a contract');
    require(c.treasury != address(0), 'TREASURY_ADDRESS not set');
    require(c.boostKeeper != address(0) && c.boostKeeper != DEAD, 'BOOST_KEEPER_ADDRESS not set');
    require(c.maxBoostPerBatch > 0, 'MAX_BOOST_PER_BATCH is zero');
    require(c.timelockDelay >= 1 days, 'TIMELOCK_DELAY below 24h');
    require(DEAD.code.length == 0, 'DEAD has code on this chain');
  }

  function _slotAddress(address target, bytes32 slot) internal view returns (address) {
    return address(uint160(uint256(vm.load(target, slot))));
  }

  function _logConfig(Config memory c) internal pure {
    console.log('=== EarnVaultJA deployment config ===');
    console.log('USDSC:', c.usdsc);
    console.log('Safe (owner, pauser, timelock proposer/executor):', c.safe);
    console.log('Treasury:', c.treasury);
    console.log('Boost keeper:', c.boostKeeper);
    console.log('Max boost per batch:', c.maxBoostPerBatch);
    console.log('Timelock delay (s):', c.timelockDelay);
    console.log('Pause at deploy:', c.pauseAtDeploy);
  }

  function _logDeployment(Deployment memory d) internal pure {
    console.log('=== EarnVaultJA deployed ===');
    console.log('Vault (proxy):', address(d.vault));
    console.log('Implementation:', address(d.implementation));
    console.log('ProxyAdmin:', address(d.proxyAdmin));
    console.log('TimelockController:', address(d.timelock));
    console.log('Next: the Safe calls acceptOwnership() on the vault');
  }
}
