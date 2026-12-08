// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {ERC20BurnableUpgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20BurnableUpgradeable.sol";
import {ERC20PermitUpgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20PermitUpgradeable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title TokenFeatures
/// @notice The optional features of a market token, as bits of one `uint8` set, and the limits checked when a token is created.
/// @dev Every constant is internal, so each contract that uses one compiles the value into its own code.
library TokenFeatures {
    /// @notice Holder rewards: reward accounting, the eligible supply kept in storage and the holder list.
    uint8 internal constant REWARDS = 1;
    /// @notice Community takeover votes: the takeover contract may lock a voter's tokens.
    uint8 internal constant VOTES = 2;
    /// @notice A second reward stream that carries the Social Handle escrow. Valid only together with `REWARDS`.
    uint8 internal constant ESCROW_STREAM = 4;
    /// @notice Every feature bit together. A set with any other bit is not valid.
    uint8 internal constant ALL = 7;
    /// @notice Longest accepted metadata pointer (`contractURI`), in bytes.
    uint256 internal constant MAX_CONTRACT_URI_BYTES = 512;
}

/// @title RewardBase
/// @notice ERC-20 base of every market token. Each token has a fixed set of features, chosen at launch: sharing the market's fees
///         with holders, a second reward stream for a Social Handle escrow, and locks for community takeover votes. A transfer
///         does only the work of the features that are on; with none it is a plain ERC-20 transfer.
/// @dev Rewards use magnified dividend accounting: a running reward per token, scaled by 2^128, plus a per-holder correction that
///      every transfer updates, so a holder's earnings follow their balance without a loop over holders.
///      Stream 0 carries ordinary holder rewards. A token with the escrow stream also has stream 1, which carries the Social
///      Handle escrow.
///      Tokens received and sent again within one transaction earn nothing: EIP-1153 transient storage tracks such "fresh" tokens,
///      their gain cannot be paid out in that transaction, and on leaving they forfeit it to the next distribution. This removes
///      the value of flash-loaning the token around a distribution.
///      The protocol contracts that hold or route tokens earn no rewards and have no voting power. They are immutables of the
///      implementation, shared by every clone, so the exclusion list needs no storage and can never change. The factory sets the
///      token's fee module once; only the module may distribute rewards and record payouts. Until a module is set, a token with
///      rewards keeps its eligible supply but no reward corrections, holder list or fresh-token tracking.
///      A token launched with votes but without rewards can have rewards turned on once by its module, for good
///      (`activateRewards`); until then its transfers pay for the vote locks only.
///      The token keeps no balance or supply history.
abstract contract RewardBase is ERC20BurnableUpgradeable, ERC20PermitUpgradeable {
    /// @notice Feature bit of holder rewards: reward accounting, the eligible supply kept in storage and the holder list.
    uint8 public constant FEATURE_REWARDS = TokenFeatures.REWARDS;
    /// @notice Feature bit of community takeover votes: the takeover contract may lock a voter's tokens.
    uint8 public constant FEATURE_VOTES = TokenFeatures.VOTES;
    /// @notice Feature bit of the second reward stream, which carries the Social Handle escrow. Valid only with `FEATURE_REWARDS`.
    uint8 public constant FEATURE_ESCROW_STREAM = TokenFeatures.ESCROW_STREAM;
    /// @notice Longest accepted metadata pointer (`contractURI`), in bytes.
    uint256 public constant MAX_CONTRACT_URI_BYTES = TokenFeatures.MAX_CONTRACT_URI_BYTES;
    /// @notice Smallest balance, in token base units (18 decimals), that puts an earning address on the holder list: 10,000 tokens.
    uint256 public constant MIN_INDEX_BALANCE = 10_000e18;
    /// @notice Smallest eligible supply, in token base units, across which `distribute` shares rewards: one whole token. Below it,
    ///         `distribute` returns false and the module keeps the rewards.
    uint256 public constant MIN_ELIGIBLE_SUPPLY = 1e18;

    /// @dev The burn address tokens are commonly sent to. It earns no rewards.
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;
    /// @dev Fixed-point scale of the reward per token, so small rewards over a large supply do not round to zero.
    uint256 private constant MAGNITUDE = 2 ** 128;
    /// @dev Fixed, arbitrary tag that places the fresh-token amounts in their own transient storage slots, apart from any other
    ///      transient data (see `_freshSlot`). Transient storage clears at the end of every transaction, so these slots never grow
    ///      permanent storage.
    uint256 private constant FRESH_TAG = 0x7b9f4e6a3c1d2e5f8a0b9c4d7e6f1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f;
    /// @dev The same kind of tag as `FRESH_TAG`, for the fresh-token weights (see `_freshWeightSlot`).
    uint256 private constant FRESH_WEIGHT_TAG = 0x9c8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f1a0b9c8d;

    /// @notice The launch factory, the only address that may set the module. It earns no rewards.
    address public immutable factory;
    /// @notice The adapter that holds every market's liquidity. It earns no rewards.
    address public immutable adapter;
    /// @notice The Uniswap v4 pool manager, which holds the tokens of every pool. It earns no rewards.
    address public immutable poolManager;
    /// @notice The protocol's Uniswap v4 hook. It earns no rewards.
    address public immutable hook;
    /// @notice The fee ledger. It earns no rewards.
    address public immutable feeLedger;
    /// @notice The protocol's router. It earns no rewards.
    address public immutable router;
    /// @dev The community takeover contract, reported by `takeover()` on a token with `FEATURE_VOTES`.
    address private immutable _takeover;

    /// @notice The market's fee module, the only address that may distribute rewards and record payouts. It earns no rewards.
    ///         Zero until the factory sets it, and for good on a token launched without a module.
    address public module;
    /// @dev True once the module turned holder rewards on for a token launched without `FEATURE_REWARDS`. It never goes back to
    ///      false. Packed with `module`, so a transfer reads both from one slot.
    bool private _rewardsActivated;
    /// @dev The feature set of a token that keeps it in storage, packed with `module` so a transfer reads both from one slot.
    ///      Unused (zero) on a token whose `features()` reads the set from its own code.
    uint8 internal _storedFeatures;

    /// @dev Largest reward per token that keeps `rewardPerToken * balance` inside int256 for any balance up to the supply cap.
    ///      Written only once rewards are on.
    uint256 private _maxRewardPerToken;
    /// @dev Total balance, in token base units, of the addresses that earn rewards. Kept only while rewards are on.
    uint256 private _eligibleSupply;

    /// @notice Tokens of an account locked behind open takeover votes, in token base units. Always zero on a token without
    ///         `FEATURE_VOTES`.
    mapping(address account => uint256 amount) public lockedOf;
    /// @notice Position of an address in the holder list, plus one. Zero means not listed.
    mapping(address account => uint256 indexPlusOne) public holderIndexPlusOne;

    /// @dev The holder list: earning addresses holding at least `MIN_INDEX_BALANCE`, in no fixed order.
    address[] private _holders;
    /// @dev Running reward per token of each stream, scaled by `MAGNITUDE`.
    uint256[2] private _rewardPerToken;
    /// @dev Per-stream correction of each holder, scaled by `MAGNITUDE`. Added to `rewardPerToken * balance`, it gives what the
    ///      holder has earned.
    mapping(address account => int256)[2] private _corrections;
    /// @dev Per-stream payouts recorded for each holder, in the reward asset's base units.
    mapping(address account => uint256)[2] private _paid;
    /// @dev Magnified rewards forfeited by fresh tokens, per stream, waiting to be added to the next distribution.
    uint256[2] private _forfeited;

    /// @notice The fee module was set.
    /// @param module The market module.
    event ModuleSet(address indexed module);
    /// @notice Holder rewards were turned on for a token launched without them.
    /// @param eligibleSupply The eligible supply at that moment, in token base units.
    event RewardsActivated(uint256 eligibleSupply);
    /// @notice An address joined the holder list.
    /// @param account The holder.
    /// @param index Its zero-based position in the list.
    event HolderIndexed(address indexed account, uint256 indexed index);
    /// @notice An address left the holder list.
    /// @param account The former holder.
    /// @param index The position it held. Unless it was the last entry, the holder that was last now sits at this position.
    event HolderRemoved(address indexed account, uint256 indexed index);
    /// @notice Rewards were shared across eligible holders.
    /// @param stream The reward stream.
    /// @param amount Rewards shared, in the reward asset's base units. Earlier forfeited rewards may be shared with it.
    /// @param eligibleSupply The eligible supply the rewards were shared across, in token base units.
    event RewardsDistributed(uint8 indexed stream, uint256 amount, uint256 eligibleSupply);
    /// @notice A payout to `account` was recorded.
    /// @param stream The reward stream.
    /// @param account The holder paid.
    /// @param amount The amount paid, in the reward asset's base units.
    event PayoutRecorded(uint8 indexed stream, address indexed account, uint256 amount);

    /// @notice Thrown when a caller other than the factory sets the module.
    error NotFactory();
    /// @notice Thrown when a caller other than the module calls a module-only function.
    error NotModule();
    /// @notice Thrown when the module is set a second time.
    error ModuleAlreadySet();
    /// @notice Thrown when rewards are turned on for a token that already has them.
    error RewardsAlreadyOn();
    /// @notice Thrown when rewards are turned on for a token without `FEATURE_VOTES`, which can never get them after launch.
    error RewardsNotAvailable();
    /// @notice Thrown when the metadata pointer is longer than `MAX_CONTRACT_URI_BYTES`.
    error ContractURITooLong();
    /// @notice Thrown when a stream index is not below `streams()`.
    error InvalidStream();
    /// @notice Thrown when an initialization value, the feature set or the module address is not valid.
    error InvalidValue();
    /// @notice Thrown when a caller other than the takeover contract locks or unlocks tokens, including any caller on a token
    ///         without `FEATURE_VOTES`.
    error NotTakeover();
    /// @notice Thrown when a lock would exceed the balance, or a transfer or burn would take the balance below the locked amount.
    error TokensLocked();
    /// @notice Thrown when a recorded payout is larger than what the holder can withdraw.
    error PayoutTooLarge();

    /// @notice Fixes the protocol addresses of the token implementation.
    /// @dev Every clone reads them from the implementation's code. No address is checked; a zero address only means that role
    ///      does not exist on this chain.
    /// @param factory_ The launch factory.
    /// @param adapter_ The liquidity adapter.
    /// @param poolManager_ The Uniswap v4 pool manager.
    /// @param hook_ The protocol's Uniswap v4 hook.
    /// @param feeLedger_ The fee ledger.
    /// @param router_ The protocol's router.
    /// @param takeover_ The community takeover contract, or zero for none.
    constructor(
        address factory_,
        address adapter_,
        address poolManager_,
        address hook_,
        address feeLedger_,
        address router_,
        address takeover_
    ) {
        factory = factory_;
        adapter = adapter_;
        poolManager = poolManager_;
        hook = hook_;
        feeLedger = feeLedger_;
        router = router_;
        _takeover = takeover_;
    }

    /// @dev Validates the supply cap (non-zero, at most 2^128 - 1) and the feature set (known bits only, the escrow stream only
    ///      with rewards), and on a token with rewards derives the reward-per-token ceiling from the cap. `features()` and
    ///      `_supplyCap()` must already return the token's final values. Reverts with `InvalidValue` otherwise.
    function __RewardBase_init() internal onlyInitializing {
        uint256 set = features();
        uint256 supplyCap = _supplyCap();
        if (supplyCap == 0 || supplyCap > type(uint128).max || set > TokenFeatures.ALL) revert InvalidValue();
        if ((set & TokenFeatures.REWARDS) == 0) {
            if ((set & TokenFeatures.ESCROW_STREAM) != 0) revert InvalidValue();
        } else {
            _maxRewardPerToken = uint256(type(int256).max) / supplyCap;
        }
    }

    /// @dev An upper bound, in token base units, on any balance from now on. The reward-per-token ceiling is derived from it.
    ///      The default is `totalSupply()`: the current supply of a token that can only shrink, or the fixed coin-wide cap of a
    ///      token that reports one.
    function _supplyCap() internal view virtual returns (uint256) {
        return totalSupply();
    }

    /// @dev The EIP-712 domain reads the token name and version "1" live, so a clone needs no EIP-712 initialization.
    function _EIP712Name() internal view override returns (string memory) {
        return name();
    }

    /// @dev The EIP-712 domain version, fixed at "1".
    function _EIP712Version() internal pure override returns (string memory) {
        return "1";
    }

    /// @notice The token's feature set: any of `FEATURE_REWARDS`, `FEATURE_VOTES` and `FEATURE_ESCROW_STREAM`. Fixed at launch;
    ///         rewards turned on later do not show here (see `rewardsOn`).
    /// @return The feature bits.
    function features() public view virtual returns (uint8) {
        return _storedFeatures;
    }

    /// @notice Whether the token shares rewards with its holders: it was launched with `FEATURE_REWARDS`, or its module turned
    ///         rewards on later. Once true it stays true.
    /// @return True when rewards are on.
    function rewardsOn() public view returns (bool) {
        return (features() & TokenFeatures.REWARDS) != 0 || _rewardsActivated;
    }

    /// @notice Number of reward streams: 0 while rewards are off, 1 with rewards, 2 with the Social Handle escrow stream.
    /// @return The count.
    function streams() public view returns (uint8) {
        uint256 set = features();
        if ((set & TokenFeatures.REWARDS) == 0) return _rewardsActivated ? 1 : 0;
        return (set & TokenFeatures.ESCROW_STREAM) != 0 ? 2 : 1;
    }

    /// @notice The community takeover contract allowed to lock voting tokens.
    /// @return The takeover contract on a token with `FEATURE_VOTES`, zero otherwise.
    function takeover() public view returns (address) {
        return (features() & TokenFeatures.VOTES) != 0 ? _takeover : address(0);
    }

    /// @notice Whether an address earns no rewards, is kept off the holder list and has no voting power.
    /// @dev Computed, not stored: true for the factory, the token itself, the burn address `0x…dEaD`, the adapter, the pool
    ///      manager, the hook, the fee ledger, the router, the token's module once set, and the zero address.
    /// @param account The address to check.
    /// @return True when the address is excluded.
    function rewardExcluded(address account) public view returns (bool) {
        return _excluded(account, module);
    }

    /// @notice Total balance, in token base units, of the addresses that earn rewards (all holders not in `rewardExcluded`).
    /// @dev A token whose rewards are on keeps the figure in storage. Any other token computes it on the call, as the supply
    ///      on this chain less the balances of the excluded addresses.
    /// @return The eligible supply.
    function eligibleSupply() public view returns (uint256) {
        return rewardsOn() ? _eligibleSupply : _computedEligibleSupply();
    }

    /// @dev The supply on this chain less the balances of the excluded addresses, read from the balances themselves.
    function _computedEligibleSupply() private view returns (uint256) {
        address[10] memory excluded = [address(this), DEAD, factory, adapter, poolManager, hook, feeLedger, router, module, _alsoExcluded()];
        uint256 supply = ERC20Upgradeable.totalSupply();
        for (uint256 i; i < excluded.length; ++i) {
            address account = excluded[i];
            // An address that fills two roles is counted once.
            bool repeated;
            for (uint256 j; j < i; ++j) {
                if (excluded[j] == account) {
                    repeated = true;
                    break;
                }
            }
            if (!repeated) supply -= balanceOf(account);
        }
        return supply;
    }

    /// @notice Sets the market's fee module, which distributes rewards and from then on earns none itself.
    /// @dev Only the factory, once. Reverts with `NotFactory` for another caller, `InvalidValue` on the zero address and
    ///      `ModuleAlreadySet` on a second call. Allowed on a token with any feature set. On a token whose rewards are on, a
    ///      balance the module already holds leaves the eligible supply.
    /// @param module_ The market module.
    function setModule(address module_) external {
        if (msg.sender != factory) revert NotFactory();
        if (module_ == address(0)) revert InvalidValue();
        if (module != address(0)) revert ModuleAlreadySet();
        if (rewardsOn() && !_excluded(module_, address(0))) {
            uint256 held = balanceOf(module_);
            if (held != 0) {
                _eligibleSupply -= held;
                _unindex(module_);
            }
        }
        module = module_;
        emit ModuleSet(module_);
    }

    /// @notice Turns holder rewards on for a token launched without them. It cannot be undone. From then on the token behaves
    ///         like one launched with `FEATURE_REWARDS` and one stream, and every address that earns rewards earns on the balance
    ///         it holds, including tokens held before this call.
    /// @dev Only the module; any other caller gets `NotModule`. Reverts with `RewardsAlreadyOn` when rewards are on already and
    ///      with `RewardsNotAvailable` on a token without `FEATURE_VOTES`. The eligible supply starts as the supply on this chain
    ///      less the balances of the excluded addresses, and the reward-per-token ceiling is derived from the supply cap at this
    ///      moment. The reward per token and every correction are still zero, so no holder needs a write to start earning.
    ///      Holders are not on the holder list until they next send or receive tokens, or `indexHolders` lists them.
    function activateRewards() external {
        if (msg.sender != module) revert NotModule();
        uint256 set = features();
        if ((set & TokenFeatures.REWARDS) != 0 || _rewardsActivated) revert RewardsAlreadyOn();
        // A transfer of a token with no features returns before it reads this flag, so such a token must never set it.
        if ((set & TokenFeatures.VOTES) == 0) revert RewardsNotAvailable();
        uint256 supply = _computedEligibleSupply();
        _eligibleSupply = supply;
        _maxRewardPerToken = uint256(type(int256).max) / _supplyCap();
        _rewardsActivated = true;
        emit RewardsActivated(supply);
    }

    /// @notice Adds holders to the holder list. Anyone may call, for any accounts.
    /// @dev Lists each account that earns rewards, holds at least `MIN_INDEX_BALANCE` and is not listed yet, and skips every
    ///      other entry without reverting. Does nothing while rewards are off or no module is set. Meant for holders who held
    ///      their tokens before rewards were turned on; transfers list and unlist holders by themselves.
    /// @param accounts The accounts to list.
    function indexHolders(address[] calldata accounts) external {
        address module_ = module;
        if (module_ == address(0) || !rewardsOn()) return;
        for (uint256 i; i < accounts.length; ++i) {
            address account = accounts[i];
            if (!_excluded(account, module_) && balanceOf(account) >= MIN_INDEX_BALANCE) _index(account);
        }
    }

    /// @notice Locks `amount` more of `account`'s tokens behind a takeover vote. Locked tokens cannot be transferred or burned.
    /// @dev Only the takeover contract, on a token with `FEATURE_VOTES`; any other call reverts with `NotTakeover`. Reverts with
    ///      `TokensLocked` when the total locked would exceed the balance.
    /// @param account The voter.
    /// @param amount Tokens to lock, in token base units.
    function lock(address account, uint256 amount) external {
        if (msg.sender != takeover()) revert NotTakeover();
        uint256 locked = lockedOf[account] + amount;
        if (locked > balanceOf(account)) revert TokensLocked();
        lockedOf[account] = locked;
    }

    /// @notice Releases `amount` of `account`'s locked tokens.
    /// @dev Only the takeover contract, on a token with `FEATURE_VOTES`; any other call reverts with `NotTakeover`. Reverts on
    ///      underflow when `amount` exceeds what is locked.
    /// @param account The voter.
    /// @param amount Tokens to release, in token base units.
    function unlock(address account, uint256 amount) external {
        if (msg.sender != takeover()) revert NotTakeover();
        lockedOf[account] -= amount;
    }

    /// @notice Shares `amount` of rewards across eligible holders on `stream`, in proportion to their balances.
    /// @dev Only the module, so only once the factory has set it. This only updates accounting; the module holds the reward asset
    ///      and pays it out. Rewards forfeited by fresh tokens are added to the share. Reverts with `InvalidStream` when `stream`
    ///      is not below `streams()`, which is always the case on a token without rewards. Returns false, and changes nothing, when
    ///      the eligible supply is below `MIN_ELIGIBLE_SUPPLY`, `amount` is zero or above 2^128 - 1, the share rounds to zero, or
    ///      the reward per token would pass its ceiling; the module then keeps the rewards. Rounding is down, so the module never
    ///      owes more than it received.
    /// @param stream The reward stream.
    /// @param amount Rewards to share, in the reward asset's base units.
    /// @return distributed True when the rewards were shared.
    function distribute(uint8 stream, uint256 amount) external returns (bool distributed) {
        if (msg.sender != module) revert NotModule();
        if (stream >= streams()) revert InvalidStream();
        uint256 supply = _eligibleSupply;
        if (supply < MIN_ELIGIBLE_SUPPLY || amount == 0 || amount > type(uint128).max) return false;
        uint256 forfeited = _forfeited[stream];
        uint256 increase = Math.mulDiv(amount, MAGNITUDE, supply) + forfeited / supply;
        if (increase == 0) return false;
        uint256 next = _rewardPerToken[stream] + increase;
        if (next > _maxRewardPerToken) return false;
        _rewardPerToken[stream] = next;
        if (forfeited >= supply) _forfeited[stream] = forfeited % supply;
        emit RewardsDistributed(stream, amount, supply);
        return true;
    }

    /// @notice Records that `amount` was paid to `account` on `stream`.
    /// @dev Only the module. Reverts with `PayoutTooLarge` when `amount` exceeds `withdrawable(stream, account)`.
    /// @param stream The reward stream.
    /// @param account The holder paid.
    /// @param amount The amount paid, in the reward asset's base units.
    function recordPayout(uint8 stream, address account, uint256 amount) external {
        if (msg.sender != module) revert NotModule();
        if (amount > withdrawable(stream, account)) revert PayoutTooLarge();
        _paid[stream][account] += amount;
        emit PayoutRecorded(stream, account, amount);
    }

    /// @notice What `account` has earned on `stream` and not yet been paid.
    /// @dev Leaves out what tokens received in the current transaction earned since they arrived. Reverts on an unknown stream.
    /// @param stream The reward stream.
    /// @param account The holder.
    /// @return The amount, in the reward asset's base units.
    function withdrawable(uint8 stream, address account) public view returns (uint256) {
        if (stream >= streams()) revert InvalidStream();
        uint256 earned = accumulated(stream, account);
        uint256 unavailable = _paid[stream][account] + _freshGain(stream, account) / MAGNITUDE;
        return earned > unavailable ? earned - unavailable : 0;
    }

    /// @notice Everything `account` has earned on `stream`, paid or not.
    /// @dev Rounds down. Zero for an excluded address. Reverts on an unknown stream.
    /// @param stream The reward stream.
    /// @param account The holder.
    /// @return The amount, in the reward asset's base units.
    function accumulated(uint8 stream, address account) public view returns (uint256) {
        if (stream >= streams()) revert InvalidStream();
        uint256 balance = _excluded(account, module) ? 0 : balanceOf(account);
        int256 magnified = int256(_rewardPerToken[stream] * balance) + _corrections[stream][account];
        return uint256(magnified) / MAGNITUDE;
    }

    /// @notice Number of addresses on the holder list.
    /// @return The count.
    function holderCount() external view returns (uint256) {
        return _holders.length;
    }

    /// @notice The holder at position `index` of the holder list. The order changes as holders leave.
    /// @dev Reverts when `index` is not below `holderCount()`.
    /// @param index Zero-based position.
    /// @return The holder.
    function holderAt(uint256 index) external view returns (address) {
        return _holders[index];
    }

    /// @dev One more address that earns no rewards, for a token that has one beyond the shared list. Zero for none.
    function _alsoExcluded() internal view virtual returns (address) {
        return address(0);
    }

    /// @dev Whether `account` earns no rewards, given the token's module. The zero address counts as excluded, so a mint has no
    ///      earning sender and a burn no earning receiver.
    function _excluded(address account, address module_) private view returns (bool) {
        return account == address(0) || account == module_ || account == address(this) || account == DEAD || account == factory
            || account == adapter || account == poolManager || account == hook || account == feeLedger || account == router
            || account == _alsoExcluded();
    }

    /// @dev Runs on every transfer, mint and burn, after the balances move. A token with neither votes nor rewards stops after
    ///      reading its feature set, with no storage read: its rewards can never be turned on, because `activateRewards` needs
    ///      the vote feature. Otherwise, in order and only for what is on: enforces voting locks, reads the module and the
    ///      rewards flag from their one shared slot and stops there while rewards are off, keeps the eligible supply in step and,
    ///      once a module is set, moves reward corrections with the tokens so earnings stay with the sender, tracks fresh
    ///      tokens, and updates the holder list.
    function _update(address from, address to, uint256 value) internal virtual override {
        super._update(from, to, value);
        uint256 set = features();
        if ((set & (TokenFeatures.VOTES | TokenFeatures.REWARDS)) == 0) return;
        if ((set & TokenFeatures.VOTES) != 0 && from != address(0) && balanceOf(from) < lockedOf[from]) revert TokensLocked();

        // One storage read gives both the module and the flag.
        address module_;
        bool activated;
        assembly ("memory-safe") {
            let packed := sload(module.slot)
            module_ := and(shr(mul(module.offset, 8), packed), 0xffffffffffffffffffffffffffffffffffffffff)
            activated := and(shr(mul(_rewardsActivated.offset, 8), packed), 0xff)
        }
        if ((set & TokenFeatures.REWARDS) == 0 && !activated) return;

        bool fromEarns = !_excluded(from, module_);
        bool toEarns = !_excluded(to, module_);
        if (fromEarns != toEarns) {
            if (fromEarns) _eligibleSupply -= value;
            else _eligibleSupply += value;
        }

        if (module_ != address(0)) {
            uint256 count = (set & TokenFeatures.ESCROW_STREAM) != 0 ? 2 : 1;
            for (uint256 stream; stream < count; ++stream) {
                uint256 perToken = _rewardPerToken[stream];
                if (perToken == 0) continue;
                int256 correction = int256(perToken * value);
                if (fromEarns) _corrections[stream][from] += correction;
                if (toEarns) _corrections[stream][to] -= correction;
            }
            // Minted tokens (the launch supply and bridge deliveries) are not tracked as fresh: they cannot be borrowed and
            // returned within one transaction.
            if (fromEarns) _spendFresh(from, value, count);
            if (toEarns && from != address(0)) _addFresh(to, value, count);
            if (fromEarns && balanceOf(from) < MIN_INDEX_BALANCE) _unindex(from);
            if (toEarns && balanceOf(to) >= MIN_INDEX_BALANCE) _index(to);
        }
    }

    /// @dev Transient slot holding an account's fresh amount (low 192 bits) packed with the timestamp it was written at (high 64
    ///      bits). A value written at another timestamp is stale and read as zero; the timestamp keeps this true even where transient
    ///      storage is not cleared between steps, such as multi-step simulations.
    function _freshSlot(address account) private pure returns (bytes32 slot) {
        assembly ("memory-safe") {
            mstore(0x00, FRESH_TAG)
            mstore(0x20, account)
            slot := keccak256(0x00, 0x40)
        }
    }

    /// @dev Transient slot holding, per stream, the fresh tokens' weight: the sum of `rewardPerToken * amount` at each arrival,
    ///      magnified. The reward per token now times the fresh amount, minus this weight, is what fresh tokens have gained.
    function _freshWeightSlot(uint256 stream, address account) private pure returns (bytes32 slot) {
        assembly ("memory-safe") {
            mstore(0x00, xor(FRESH_WEIGHT_TAG, stream))
            mstore(0x20, account)
            slot := keccak256(0x00, 0x40)
        }
    }

    /// @dev Magnified rewards that `account`'s fresh tokens gained on `stream` since they arrived in this transaction.
    function _freshGain(uint8 stream, address account) private view returns (uint256) {
        bytes32 slot = _freshSlot(account);
        uint256 raw;
        assembly ("memory-safe") {
            raw := tload(slot)
        }
        uint256 amount = uint192(raw);
        if (uint64(raw >> 192) != uint64(block.timestamp) || amount == 0) return 0;
        uint256 atNow = _rewardPerToken[stream] * amount;
        bytes32 wSlot = _freshWeightSlot(stream, account);
        uint256 atArrival;
        assembly ("memory-safe") {
            atArrival := tload(wSlot)
        }
        return atNow > atArrival ? atNow - atArrival : 0;
    }

    /// @dev Records `value` tokens arriving at `account` as fresh, with their weight at the current reward per token on each of
    ///      the token's `count` streams. A stale entry from an earlier timestamp is reset first.
    function _addFresh(address account, uint256 value, uint256 count) private {
        bytes32 slot = _freshSlot(account);
        uint256 raw;
        assembly ("memory-safe") {
            raw := tload(slot)
        }
        uint256 amount;
        if (uint64(raw >> 192) != uint64(block.timestamp)) {
            for (uint256 stream; stream < count; ++stream) {
                bytes32 wSlot = _freshWeightSlot(stream, account);
                assembly ("memory-safe") {
                    tstore(wSlot, 0)
                }
            }
        } else {
            amount = uint192(raw);
        }
        amount += value;
        uint256 packed = (uint256(uint64(block.timestamp)) << 192) | uint192(amount);
        assembly ("memory-safe") {
            tstore(slot, packed)
        }
        for (uint256 stream; stream < count; ++stream) {
            uint256 added = _rewardPerToken[stream] * value;
            if (added == 0) continue;
            bytes32 wSlot = _freshWeightSlot(stream, account);
            assembly ("memory-safe") {
                tstore(wSlot, add(tload(wSlot), added))
            }
        }
    }

    /// @dev Fresh tokens are spent first when `account` sends. They forfeit what they gained since arriving, on each of the
    ///      token's `count` streams: the sender's correction drops by that amount and it is queued in `_forfeited` for the next
    ///      distribution, so a flash loan earns nothing.
    function _spendFresh(address account, uint256 value, uint256 count) private {
        bytes32 slot = _freshSlot(account);
        uint256 raw;
        assembly ("memory-safe") {
            raw := tload(slot)
        }
        uint256 amount = uint192(raw);
        if (uint64(raw >> 192) != uint64(block.timestamp) || amount == 0) return;
        uint256 spent = value < amount ? value : amount;
        for (uint256 stream; stream < count; ++stream) {
            bytes32 wSlot = _freshWeightSlot(stream, account);
            uint256 weight;
            assembly ("memory-safe") {
                weight := tload(wSlot)
            }
            // The spent share of the weight rounds up, so the forfeit rounds down and never exceeds the real gain.
            uint256 weightSpent = Math.mulDiv(weight, spent, amount, Math.Rounding.Ceil);
            if (weightSpent > weight) weightSpent = weight;
            uint256 atNow = _rewardPerToken[stream] * spent;
            if (atNow > weightSpent) {
                uint256 forfeited = atNow - weightSpent;
                _corrections[stream][account] -= int256(forfeited);
                _forfeited[stream] += forfeited;
            }
            uint256 remainingWeight = weight - weightSpent;
            assembly ("memory-safe") {
                tstore(wSlot, remainingWeight)
            }
        }
        uint256 packed = (uint256(uint64(block.timestamp)) << 192) | uint192(amount - spent);
        assembly ("memory-safe") {
            tstore(slot, packed)
        }
    }

    /// @dev Appends `account` to the holder list unless it is already listed.
    function _index(address account) private {
        if (holderIndexPlusOne[account] != 0) return;
        _holders.push(account);
        holderIndexPlusOne[account] = _holders.length;
        emit HolderIndexed(account, _holders.length - 1);
    }

    /// @dev Removes `account` from the holder list if it is listed. The last holder moves into the freed position, so the list
    ///      stays dense and removal costs constant gas.
    function _unindex(address account) private {
        uint256 position = holderIndexPlusOne[account];
        if (position == 0) return;
        uint256 index = position - 1;
        uint256 lastIndex = _holders.length - 1;
        if (index != lastIndex) {
            address moved = _holders[lastIndex];
            _holders[index] = moved;
            holderIndexPlusOne[moved] = position;
        }
        _holders.pop();
        holderIndexPlusOne[account] = 0;
        emit HolderRemoved(account, index);
    }
}
