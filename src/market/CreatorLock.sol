// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {LaunchFactory} from "../core/LaunchFactory.sol";
import {MarketCore} from "../core/MarketCore.sol";

/// @title IModuleClaimAll
/// @notice The fee module call a lock box uses to collect everything the module owes it.
interface IModuleClaimAll {
    /// @notice Pays everything the module owes the caller to `to`.
    /// @param to Receiver of the payment.
    /// @return quotePaid Quote paid, in the market's quote token.
    function claimAll(address to) external returns (uint256 quotePaid);
}

/// @title ICreatorLockEvents
/// @notice Event hooks a lock box calls on `CreatorLock` so every claim is emitted from one address.
interface ICreatorLockEvents {
    /// @notice Records a principal claim.
    /// @param token The market's token.
    /// @param creator The creator paid.
    /// @param amount Principal paid, in market tokens.
    function emitClaimed(address token, address creator, uint256 amount) external;
    /// @notice Records a reward or swept-asset claim.
    /// @param token The market's token.
    /// @param creator The receiver paid: the creator, or the receiver the creator chose with `claimAssetTo`.
    /// @param asset The asset paid, or address zero for the native coin.
    /// @param amount Amount paid, in `asset` units.
    function emitRewardClaimed(address token, address creator, address asset, uint256 amount) external;
}

/// @title CreatorLockBox
/// @notice Holds one creator's locked launch buy for one market. Rewards the locked tokens earn can be claimed at any time;
///         the principal unlocks at `unlockAt` and then vests linearly until `vestEnd`.
/// @dev Deployed as a deterministic clone per token by `CreatorLock`, which is the only account that can initialize it.
///      Anyone may trigger a claim, and its funds go to `creator`. Only the creator can send rewards to another receiver,
///      with `claimAssetTo`. Claim events are emitted through `CreatorLock` so indexers watch one address instead of every box.
contract CreatorLockBox is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @notice The `CreatorLock` that deployed the implementation. Clones share it, as it is an immutable.
    address public immutable maker;
    /// @notice Most gas, in gas units, `claim` gives the quote balance read and each token transfer of its sweeps, so a token
    ///         that burns gas cannot keep principal locked.
    uint256 public constant QUOTE_CALL_GAS = 300_000;

    /// @notice The market's token held in the box.
    address public token;
    /// @notice The creator who receives every claim.
    address public creator;
    /// @notice The market's quote token, or address zero for the native coin.
    address public quote;
    /// @notice Unix time, in seconds, at which principal starts to unlock.
    uint64 public unlockAt;
    /// @notice Unix time, in seconds, at which all principal is unlocked. Equal to `unlockAt` when there is no vesting.
    uint64 public vestEnd;
    /// @notice Principal locked at the start, in market tokens.
    uint128 public amount;
    /// @notice Principal already claimed, in market tokens.
    uint128 public claimed;

    /// @notice Thrown when `initialize` is called by anyone but `maker` or a second time, or when `claimAssetTo` is called by
    ///         anyone but the creator or with a zero receiver.
    error Unauthorized();
    /// @notice Thrown when `claimAsset` or `claimAssetTo` cannot send the native coin to its receiver.
    error NativeTransferFailed();

    /// @notice Records the deployer, `CreatorLock`, as `maker`.
    constructor() {
        maker = msg.sender;
    }

    /// @notice Sets the lock terms. Callable once, by `maker` only.
    /// @param token_ The market's token.
    /// @param creator_ The creator who receives every claim.
    /// @param quote_ The market's quote token, or address zero for the native coin.
    /// @param amount_ Principal locked, in market tokens.
    /// @param unlockAt_ Unix time, in seconds, at which principal starts to unlock.
    /// @param vestEnd_ Unix time, in seconds, at which all principal is unlocked.
    function initialize(address token_, address creator_, address quote_, uint128 amount_, uint64 unlockAt_, uint64 vestEnd_) external {
        if (msg.sender != maker || token != address(0)) revert Unauthorized();
        token = token_;
        creator = creator_;
        quote = quote_;
        amount = amount_;
        unlockAt = unlockAt_;
        vestEnd = vestEnd_;
    }

    /// @notice Pays the creator everything claimable now: unlocked principal, rewards owed by the fee module, and any quote or
    ///         excess market tokens held by the box. Anyone may call; funds always go to `creator`.
    /// @dev Before `unlockAt` no principal moves. A failing module claim is skipped so principal can still be released.
    ///      Market tokens above the still-locked principal are swept, so self-token rewards paid to the box reach the creator.
    ///      A sweep the creator cannot receive (a contract that refuses the native coin, a quote that blocks the transfer) is
    ///      skipped too: the balance stays in the box for a later `claim` or `claimAsset`, and the principal is still released.
    /// @return tokens Principal released by this call, in market tokens.
    function claim() external nonReentrant returns (uint256 tokens) {
        address token_ = token;
        address creator_ = creator;
        address quote_ = quote;

        tokens = claimable();
        if (tokens != 0) {
            claimed += uint128(tokens);
            IERC20(token_).safeTransfer(creator_, tokens);
            ICreatorLockEvents(maker).emitClaimed(token_, creator_, tokens);
        }

        // The module pays the box, not the creator: a creator that cannot receive the payment would otherwise leave it owed in the
        // module, out of reach of `claimAssetTo`. Swept on below, or sent elsewhere by the creator with `claimAssetTo`.
        address module = _module(token_);
        if (module != address(0)) {
            try IModuleClaimAll(module).claimAll(address(this)) {} catch {}
        }

        // Quote can reach the box directly, for example through automatic holder payouts. The balance is read so that a quote
        // whose `balanceOf` fails or returns something malformed reads as zero and cannot undo the principal released above.
        uint256 heldQuote = quote_ == address(0) ? address(this).balance : _tryBalance(quote_);
        if (heldQuote != 0) _trySweepAsset(token_, creator_, quote_, heldQuote);

        // Only market tokens above the still-locked principal may leave the box.
        uint256 stillLocked = amount - claimed;
        uint256 heldToken = IERC20(token_).balanceOf(address(this));
        if (heldToken > stillLocked) {
            _trySweepAsset(token_, creator_, token_, heldToken - stillLocked);
        }
    }

    /// @notice Pays the creator the unlocked principal only, touching nothing but the market token. Anyone may call.
    /// @dev The way out that no quote token can block: unlike `claim`, it makes no call to the fee module or the quote, so
    ///      principal is released whatever those do. Rewards stay for a later `claim` or `claimAsset`.
    /// @return tokens Principal released by this call, in market tokens.
    function claimPrincipal() external nonReentrant returns (uint256 tokens) {
        tokens = claimable();
        if (tokens != 0) {
            address token_ = token;
            address creator_ = creator;
            claimed += uint128(tokens);
            IERC20(token_).safeTransfer(creator_, tokens);
            ICreatorLockEvents(maker).emitClaimed(token_, creator_, tokens);
        }
    }

    /// @notice Sends the box's whole balance of `asset` to `creator`. Anyone may call.
    /// @dev For the market token, only the balance above the still-locked principal is sent. Use it for assets `claim` does
    ///      not sweep, such as tokens sent to the box by mistake.
    /// @param asset The asset to sweep, or address zero for the native coin.
    /// @return paid Amount sent, in `asset` units. Zero when there is nothing to send.
    function claimAsset(address asset) external nonReentrant returns (uint256 paid) {
        return _claimAssetTo(asset, creator);
    }

    /// @notice Sends the box's whole balance of `asset` to `to`. The creator only.
    /// @dev The way out for rewards when the creator cannot receive them itself, such as a creator contract that refuses the
    ///      native coin. For the market token, only the balance above the still-locked principal is sent, as in `claimAsset`.
    ///      Reverts with `Unauthorized` for any caller but the creator, or a zero `to`.
    /// @param asset The asset to send, or address zero for the native coin.
    /// @param to The receiver the creator chooses.
    /// @return paid Amount sent, in `asset` units. Zero when there is nothing to send.
    function claimAssetTo(address asset, address to) external nonReentrant returns (uint256 paid) {
        if (msg.sender != creator || to == address(0)) revert Unauthorized();
        return _claimAssetTo(asset, to);
    }

    /// @dev Sends the box's balance of `asset` to `to`, keeping the still-locked principal when `asset` is the market token.
    function _claimAssetTo(address asset, address to) private returns (uint256 held) {
        address token_ = token;
        held = asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
        if (asset == token_) {
            uint256 stillLocked = amount - claimed;
            held = held > stillLocked ? held - stillLocked : 0;
        }
        if (held == 0) return 0;
        _sweepAsset(token_, to, asset, held);
    }

    /// @notice Principal unlocked and not yet claimed.
    /// @dev Zero before `unlockAt`; then grows linearly until `vestEnd`, rounding down; all of `amount` from `vestEnd`.
    /// @return Claimable principal, in market tokens.
    function claimable() public view returns (uint256) {
        if (block.timestamp < unlockAt) return 0;
        uint256 unlocked = block.timestamp >= vestEnd ? amount : uint256(amount) * (block.timestamp - unlockAt) / (vestEnd - unlockAt);
        return unlocked - claimed;
    }

    /// @dev Sends `qty` of `asset` to `to`, the creator or the receiver the creator chose, and reverts if it fails.
    function _sweepAsset(address token_, address to, address asset, uint256 qty) private {
        if (asset == address(0)) {
            (bool ok,) = payable(to).call{value: qty}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            IERC20(asset).safeTransfer(to, qty);
        }
        ICreatorLockEvents(maker).emitRewardClaimed(token_, to, asset, qty);
    }

    /// @dev `_sweepAsset` that never reverts: when the transfer fails, the balance stays in the box and nothing is emitted. A
    ///      token transfer counts as done when the call succeeds and returns nothing or `true`. The token call gets at most
    ///      `QUOTE_CALL_GAS` and only one word of its reply is copied, so a hostile token can neither run `claim` out of gas
    ///      nor flood it with return data; a token that needs more gas is still swept by `claimAsset`.
    function _trySweepAsset(address token_, address creator_, address asset, uint256 qty) private {
        bool ok;
        if (asset == address(0)) {
            (ok,) = payable(creator_).call{value: qty}("");
        } else {
            bytes4 selector = IERC20.transfer.selector;
            assembly ("memory-safe") {
                let ptr := mload(0x40)
                mstore(ptr, selector)
                mstore(add(ptr, 0x04), creator_)
                mstore(add(ptr, 0x24), qty)
                ok := call(QUOTE_CALL_GAS, asset, 0, ptr, 0x44, ptr, 0x20)
                ok := and(ok, or(iszero(returndatasize()), and(eq(returndatasize(), 0x20), eq(mload(ptr), 1))))
            }
        }
        if (ok) ICreatorLockEvents(maker).emitRewardClaimed(token_, creator_, asset, qty);
    }

    /// @dev The box's balance of `asset`, or zero when the call fails or does not return exactly one word. Gas-capped and
    ///      copying one word, like `_trySweepAsset`.
    function _tryBalance(address asset) private view returns (uint256 held) {
        bytes4 selector = IERC20.balanceOf.selector;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            mstore(add(ptr, 0x04), address())
            let ok := staticcall(QUOTE_CALL_GAS, asset, ptr, 0x24, ptr, 0x20)
            if and(ok, eq(returndatasize(), 0x20)) { held := mload(ptr) }
        }
    }

    /// @dev The market token's fee module. A plain token has no `module()`, so a failed or malformed call reads as no module.
    function _module(address token_) private view returns (address module) {
        (bool ok, bytes memory data) = token_.staticcall(abi.encodeWithSignature("module()"));
        if (ok && data.length == 32) module = abi.decode(data, (address));
    }

    /// @notice Accepts the native coin, such as native-quote rewards.
    receive() external payable {}
}

/// @title CreatorLock
/// @notice Locks a creator's launch buy in a per-market box at a deterministic address, and emits every box's claim events.
/// @dev One box per token: the box address is derived from the token alone, so each market can have at most one lock. The
///      router buys straight into `boxFor(token)` and then calls `lock`, which checks the box holds the tokens.
contract CreatorLock {
    /// @notice Longest lock duration and longest vest duration, each, in seconds (4 years of 365 days).
    uint256 public constant MAX_DURATION = 4 * 365 days;

    /// @notice The launch factory whose `launchRouter` may create locks.
    LaunchFactory public immutable factory;
    /// @notice Market registry used to read each market's quote.
    MarketCore public immutable marketCore;
    /// @notice The `CreatorLockBox` implementation every box clones.
    address public immutable implementation;

    /// @notice A creator's launch buy was locked.
    /// @param token The market's token.
    /// @param creator The creator who receives every claim.
    /// @param box The lock box holding the tokens.
    /// @param amount Principal locked, in market tokens.
    /// @param unlockAt Unix time, in seconds, at which principal starts to unlock.
    /// @param vestEnd Unix time, in seconds, at which all principal is unlocked.
    event Locked(address indexed token, address indexed creator, address box, uint256 amount, uint64 unlockAt, uint64 vestEnd);
    /// @notice Unlocked principal was paid to the creator.
    /// @param token The market's token.
    /// @param creator The creator paid.
    /// @param amount Principal paid, in market tokens.
    event LockClaimed(address indexed token, address indexed creator, uint256 amount);
    /// @notice A box paid out rewards or another asset it held.
    /// @param token The market's token.
    /// @param creator The receiver paid: the creator, or the receiver the creator chose with `CreatorLockBox.claimAssetTo`.
    /// @param asset The asset paid, or address zero for the native coin.
    /// @param amount Amount paid, in `asset` units.
    event LockRewardClaimed(address indexed token, address indexed creator, address indexed asset, uint256 amount);

    /// @notice Thrown when `lock` is not called by the factory's launch router, or an event hook is not called by the token's box.
    error Unauthorized();
    /// @notice Thrown when lock terms are out of range or the box does not hold the locked amount.
    error InvalidLock();

    /// @notice Creates the lock and deploys the box implementation, whose `maker` is this contract.
    /// @param factory_ The launch factory whose router may create locks.
    /// @param marketCore_ The market registry.
    constructor(LaunchFactory factory_, MarketCore marketCore_) {
        factory = factory_;
        marketCore = marketCore_;
        implementation = address(new CreatorLockBox());
    }

    /// @notice The lock box address for `token`, whether or not it exists yet.
    /// @param token The market's token.
    /// @return The deterministic box address.
    function boxFor(address token) public view returns (address) {
        return Clones.predictDeterministicAddress(implementation, bytes32(uint256(uint160(token))));
    }

    /// @notice Creates the lock box for `token` and locks `amount` already sent to it. The factory's launch router only.
    /// @dev Reverts with `InvalidLock` when `amount` is zero or above `type(uint128).max`, `lockDuration` is zero or above
    ///      `MAX_DURATION`, `vestDuration` is above `MAX_DURATION`, or the box holds less than `amount`. Reverts when a box
    ///      already exists for `token`.
    /// @param token The market's token.
    /// @param creator The creator who receives every claim.
    /// @param amount Principal to lock, in market tokens.
    /// @param lockDuration Seconds before principal starts to unlock.
    /// @param vestDuration Seconds over which principal then vests linearly. Zero releases it all at `unlockAt`.
    /// @return box The lock box.
    function lock(address token, address creator, uint256 amount, uint256 lockDuration, uint256 vestDuration)
        external
        returns (address box)
    {
        if (msg.sender != factory.launchRouter()) revert Unauthorized();
        if (amount == 0 || amount > type(uint128).max || lockDuration == 0 || lockDuration > MAX_DURATION || vestDuration > MAX_DURATION) {
            revert InvalidLock();
        }
        box = Clones.cloneDeterministic(implementation, bytes32(uint256(uint160(token))));
        if (IERC20(token).balanceOf(box) < amount) revert InvalidLock();
        (address quote,,,,) = marketCore.tradeInfo(token);
        uint64 unlockAt = uint64(block.timestamp + lockDuration);
        uint64 vestEnd = uint64(unlockAt + vestDuration);
        CreatorLockBox(payable(box)).initialize(token, creator, quote, uint128(amount), unlockAt, vestEnd);
        emit Locked(token, creator, box, amount, unlockAt, vestEnd);
    }

    /// @notice Emits `LockClaimed`. Only the box for `token` may call.
    /// @param token The market's token.
    /// @param creator The creator paid.
    /// @param amount Principal paid, in market tokens.
    function emitClaimed(address token, address creator, uint256 amount) external {
        if (msg.sender != boxFor(token)) revert Unauthorized();
        emit LockClaimed(token, creator, amount);
    }

    /// @notice Emits `LockRewardClaimed`. Only the box for `token` may call.
    /// @param token The market's token.
    /// @param creator The receiver paid: the creator, or the receiver the creator chose with `CreatorLockBox.claimAssetTo`.
    /// @param asset The asset paid, or address zero for the native coin.
    /// @param amount Amount paid, in `asset` units.
    function emitRewardClaimed(address token, address creator, address asset, uint256 amount) external {
        if (msg.sender != boxFor(token)) revert Unauthorized();
        emit LockRewardClaimed(token, creator, asset, amount);
    }
}
