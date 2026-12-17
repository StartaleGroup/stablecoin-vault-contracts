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

interface ISafeThreshold {
  function getThreshold() external view returns (uint256);
}

/// @title DeployEarnVaultJA
/// @notice Deploys the JA App vault ("v2 (fixed rewards)"): EarnVaultJA behind a
///         TransparentUpgradeableProxy whose ProxyAdmin is owned by a 24h TimelockController.
/// @dev One broadcast:
///      1. TimelockController(24h, proposers = executors = [Safe], admin = none).
///      2. EarnVaultJA implementation.
///      3. Proxy constructed with initialize(): owner = Safe, pauser = the broadcaster for now,
///         yield redistributor and boostRewardKeeper = DEAD (no code), so no M0 yield and no
///         principal-proportional boost ever reach this vault. ProxyAdmin owned by the broadcaster.
///      4. ProxyAdmin.upgradeAndCall(proxy, same implementation, initializeV2(keeper, 100 USDSC)).
///      5. pause(): deposits closed until go-live.
///      6. ProxyAdmin.transferOwnership(timelock): every later upgrade waits 24h.
///      Then every setting is checked (verifyDeployed).
///      After this script the broadcaster holds one power: pause/unpause, until go-live.
/// @dev Go-live, one Safe batch: setPauser(Safe), then unpause(). The Safe cannot unpause before it
///      is the pauser, so the hand-over cannot be skipped. Afterwards `check(vault)` runs verifyLive.
/// @dev The vault's code links BoostRewardsLib (inherited from EarnVaultV2). On Soneium, link the
///      live library and verify with the same flag and optimizer runs = 10000:
///        --libraries src/vaults/earn/BoostRewardsLib.sol:BoostRewardsLib:0x674894C99714bf7E6Acdd9a73d46c6f9EACe66CE
///      Without it forge deploys a new library copy first; on chain 1868 the checks reject that.
/// @dev The broadcaster comes from the command line (`--account <keystore>` or `--ledger`), never
///      from the environment. Config: JA_CHAIN_ID, JA_USDSC_ADDRESS, JA_SAFE_ADDRESS,
///      JA_TREASURY_ADDRESS, JA_BOOST_KEEPER_ADDRESS.
/// @dev If a broadcast stops part way, resume it (`--resume`), then run `check(vault)`.
contract DeployEarnVaultJA is Script {
  address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
  uint256 public constant MAX_BOOST_PER_BATCH = 100e6; // USDSC (6 decimals) per onBoostCredit call
  uint256 public constant TIMELOCK_DELAY = 1 days;

  uint256 internal constant SONEIUM_CHAIN_ID = 1868;
  address internal constant SONEIUM_OWNER_SAFE = 0x3C27038D9906caa5D68355B1800625EAcaCd93dA;
  address internal constant SONEIUM_BOOST_REWARDS_LIB = 0x674894C99714bf7E6Acdd9a73d46c6f9EACe66CE;

  bytes32 internal constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
  bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
  /// @dev EarnVault ERC-7201 base; boostRewardKeeper is at offset 2 and has no public getter
  bytes32 internal constant EARN_VAULT_STORAGE_LOCATION =
    0x4acfb950108afb92cc59b268b946808304d34de46619a1e803aeac06ad89cb00;

  struct Config {
    address usdsc;
    address safe; // vault owner and (after go-live) pauser; timelock proposer, executor, canceller
    address treasury;
    address boostKeeper; // calls onBoostCredit
  }

  function loadConfig() public view returns (Config memory c) {
    require(block.chainid == vm.envUint('JA_CHAIN_ID'), 'connected to the wrong chain');
    c.usdsc = vm.envAddress('JA_USDSC_ADDRESS');
    c.safe = vm.envAddress('JA_SAFE_ADDRESS');
    c.treasury = vm.envAddress('JA_TREASURY_ADDRESS');
    c.boostKeeper = vm.envAddress('JA_BOOST_KEEPER_ADDRESS');
  }

  function run() public returns (EarnVaultJA vault) {
    Config memory c = loadConfig();
    _logConfig(c);

    vm.startBroadcast();
    (, address deployer,) = vm.readCallers();
    console.log('Deployer:', deployer);
    vault = deploy(c, deployer);
    vm.stopBroadcast();

    verifyDeployed(c, vault, deployer);
    _logDeployment(vault);
  }

  /// @notice Re-runs every check against the chain: verifyLive after go-live, verifyDeployed before
  function check(EarnVaultJA vault) external view {
    Config memory c = loadConfig();
    if (vault.pauser() == c.safe) {
      verifyLive(c, vault);
    } else {
      console.log('Go-live batch not run yet; pauser:', vault.pauser());
      verifyDeployed(c, vault, vault.pauser());
    }
  }

  /// @dev Called by run() inside the broadcast; `deployer` must be the account that sends the
  ///      transactions (it owns the ProxyAdmin until step 6 and stays pauser until go-live)
  function deploy(Config memory c, address deployer) public returns (EarnVaultJA vault) {
    _requireConfig(c);

    address[] memory safeList = new address[](1);
    safeList[0] = c.safe;
    TimelockController timelock = new TimelockController(TIMELOCK_DELAY, safeList, safeList, address(0));

    address impl = address(new EarnVaultJA());
    bytes memory initData =
      abi.encodeCall(EarnVaultUpgradeable.initialize, (c.usdsc, c.safe, DEAD, c.treasury, deployer, DEAD));
    address proxy = address(new TransparentUpgradeableProxy(impl, deployer, initData));
    vault = EarnVaultJA(payable(proxy));
    ProxyAdmin proxyAdmin = ProxyAdmin(_slotAddress(proxy, ADMIN_SLOT));

    proxyAdmin.upgradeAndCall(
      ITransparentUpgradeableProxy(proxy),
      impl,
      abi.encodeCall(EarnVaultV2.initializeV2, (c.boostKeeper, MAX_BOOST_PER_BATCH))
    );

    vault.pause();
    proxyAdmin.transferOwnership(address(timelock));
  }

  /// @notice State right after the deploy: paused, empty, the deployer is the pauser and nothing else
  function verifyDeployed(Config memory c, EarnVaultJA vault, address deployer) public view {
    TimelockController timelock = _verifyCommon(c, vault);
    require(vault.pauser() == deployer, 'pauser is not the deployer');
    require(vault.paused(), 'deposits not paused');
    require(vault.totalPrincipal() == 0 && vault.claimReserve() == 0, 'vault not empty');
    require(!timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), deployer), 'deployer is timelock admin');
    require(!timelock.hasRole(timelock.PROPOSER_ROLE(), deployer), 'deployer is proposer');
    require(!timelock.hasRole(timelock.EXECUTOR_ROLE(), deployer), 'deployer is executor');
    require(!timelock.hasRole(timelock.CANCELLER_ROLE(), deployer), 'deployer is canceller');
    console.log('All deployment checks passed');
  }

  /// @notice State after the go-live batch: the Safe holds every role and deposits are open
  function verifyLive(Config memory c, EarnVaultJA vault) public view {
    _verifyCommon(c, vault);
    require(vault.pauser() == c.safe, 'pauser is not the Safe');
    require(!vault.paused(), 'deposits still paused');
    console.log('All go-live checks passed');
  }

  function _verifyCommon(Config memory c, EarnVaultJA v) internal view returns (TimelockController timelock) {
    _requireConfig(c);
    address impl = _slotAddress(address(v), IMPL_SLOT);
    ProxyAdmin proxyAdmin = ProxyAdmin(_slotAddress(address(v), ADMIN_SLOT));
    timelock = TimelockController(payable(proxyAdmin.owner()));

    require(keccak256(bytes(v.getVersion())) == keccak256('EarnVaultJA'), 'version');
    if (block.chainid == SONEIUM_CHAIN_ID) {
      require(_codeContainsAddress(impl.code, SONEIUM_BOOST_REWARDS_LIB), 'not linked to the live BoostRewardsLib');
    }

    require(address(timelock).code.length > 0, 'ProxyAdmin owner is not the timelock');
    require(timelock.getMinDelay() == TIMELOCK_DELAY, 'timelock delay');
    require(timelock.hasRole(timelock.PROPOSER_ROLE(), c.safe), 'Safe is not proposer');
    require(timelock.hasRole(timelock.EXECUTOR_ROLE(), c.safe), 'Safe is not executor');
    require(timelock.hasRole(timelock.CANCELLER_ROLE(), c.safe), 'Safe is not canceller');
    require(!timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0)), 'anyone can execute');

    require(v.asset() == c.usdsc, 'asset');
    require(v.owner() == c.safe && v.pendingOwner() == address(0), 'owner is not the Safe');
    require(v.treasury() == c.treasury, 'treasury');
    require(v.yieldRedistributor() == DEAD, 'yield redistributor is not DEAD');
    require(_slotAddress(address(v), bytes32(uint256(EARN_VAULT_STORAGE_LOCATION) + 2)) == DEAD, 'boostRewardKeeper');
    require(v.boostKeeper() == c.boostKeeper, 'boost keeper');
    require(v.maxBoostPerBatch() == MAX_BOOST_PER_BATCH, 'per-batch cap');
    require(v.globalIndex() == 1e27, 'global index moved');
    (bool locked,) = v.depositsLocked();
    require(!locked, 'deposits locked');
  }

  function _requireConfig(Config memory c) internal view {
    require(c.usdsc.code.length > 0, 'JA_USDSC_ADDRESS not a contract');
    require(c.safe.code.length > 0, 'JA_SAFE_ADDRESS not a contract');
    require(ISafeThreshold(c.safe).getThreshold() >= 2, 'JA_SAFE_ADDRESS is not a multisig');
    if (block.chainid == SONEIUM_CHAIN_ID) {
      require(c.safe == SONEIUM_OWNER_SAFE, 'JA_SAFE_ADDRESS is not the owner Safe');
    }
    require(c.treasury != address(0), 'JA_TREASURY_ADDRESS not set');
    require(c.boostKeeper != address(0) && c.boostKeeper != DEAD, 'JA_BOOST_KEEPER_ADDRESS not set');
    require(DEAD.code.length == 0, 'DEAD has code on this chain');
  }

  function _slotAddress(address target, bytes32 slot) internal view returns (address) {
    return address(uint160(uint256(vm.load(target, slot))));
  }

  /// @dev Whether `code` contains `target` as a contiguous 20-byte sequence (a linked library address)
  function _codeContainsAddress(bytes memory code, address target) internal pure returns (bool) {
    bytes20 needle = bytes20(target);
    for (uint256 i = 0; i + 20 <= code.length; i++) {
      bytes20 window;
      assembly {
        window := mload(add(add(code, 32), i))
      }
      if (window == needle) return true;
    }
    return false;
  }

  function _logConfig(Config memory c) internal pure {
    console.log('=== EarnVaultJA deployment config ===');
    console.log('USDSC:', c.usdsc);
    console.log('Safe (owner, pauser after go-live, timelock proposer/executor):', c.safe);
    console.log('Treasury:', c.treasury);
    console.log('Boost keeper:', c.boostKeeper);
    console.log('Max boost per batch:', MAX_BOOST_PER_BATCH);
    console.log('Timelock delay (s):', TIMELOCK_DELAY);
  }

  function _logDeployment(EarnVaultJA vault) internal view {
    console.log('=== EarnVaultJA deployed ===');
    console.log('Vault (proxy):', address(vault));
    console.log('Implementation:', _slotAddress(address(vault), IMPL_SLOT));
    console.log('ProxyAdmin:', _slotAddress(address(vault), ADMIN_SLOT));
    console.log('TimelockController:', ProxyAdmin(_slotAddress(address(vault), ADMIN_SLOT)).owner());
    console.log('Next (go-live): Safe batch setPauser(Safe), unpause(); then check(vault)');
  }
}
