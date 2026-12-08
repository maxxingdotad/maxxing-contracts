// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IExttload} from "@uniswap/v4-core/src/interfaces/IExttload.sol";
import {Lock} from "@uniswap/v4-core/src/libraries/Lock.sol";
import {MarketCore} from "../core/MarketCore.sol";
import {Types} from "../libraries/Types.sol";
import {CreatorLock, CreatorLockBox} from "../market/CreatorLock.sol";
import {RewardBase} from "../tokens/RewardBase.sol";

/// @title IPoolManagerSource
/// @notice The part of a market's adapter that community takeover uses.
interface IPoolManagerSource {
    /// @notice The Uniswap v4 pool manager that holds the market's pool.
    /// @return The pool manager.
    function poolManager() external view returns (address);
}

/// @title IManagedModule
/// @notice The part of a market module that community takeover uses.
interface IManagedModule {
    /// @notice Replaces the module's manager. Callable only by the module's takeover contract while a manager is set.
    /// @param next The new manager.
    function setManagerFromTakeover(address next) external;
    /// @notice The market token the module serves.
    /// @return The market's token.
    function market() external view returns (address);
    /// @notice The module's current manager, who controls the Creator Wallets share. Zero after the manager renounced.
    /// @return The manager.
    function manager() external view returns (address);
}

/// @title CommunityTakeover
/// @notice Lets the holders of a market's token vote to replace the manager of its Creator Wallets, the account that decides
///         where the creator's share of the market's fees goes. It governs nothing else in the market.
/// @dev Applies only to markets whose token has the vote feature and names this contract as its takeover contract, and whose
///      module still has a manager; once the manager renounces, no proposal can be made or executed. There is no snapshot: voting
///      power is the voter's token balance at the moment of voting, less what the voter already has locked, and voting locks those
///      tokens in the token until the proposal is finished, so the same tokens never vote twice at once and tokens bought during
///      the vote may vote. Excluded addresses have no voting power. The holders' supply, which sets the proposal threshold and the
///      quorum, is the token's eligible supply without the principal locked in the market's `CreatorLock` box; it is read when the proposal is made and
///      saved in it, and read again at execution, where quorum must be met against the larger of the two. Tokens in the pool
///      manager are not eligible, and anyone can move tokens in and out of it inside one pool manager unlock (a liquidity
///      position, or a borrow repaid in the same unlock), so proposing and executing are refused while the pool manager is
///      unlocked, and a holders' supply lowered when the proposal was made cannot lower the quorum.
///      A proposal needs `PROPOSAL_THRESHOLD_BPS` of that supply to be made, the candidate's acceptance, a turnout of `QUORUM_BPS`,
///      and more yes than no votes. It can be executed during `executionWindow` after voting ends. An executed takeover ends every
///      proposal made before it. A token has at most `MAX_ACTIVE_PROPOSALS` proposals in voting at once.
///      No proposal can be made until `MIN_MARKET_AGE` after the market's launch, or while holders have less than
///      `MIN_ELIGIBLE_SUPPLY` between them, so one early holder cannot stand in for a community that has not formed yet or has
///      sold out.
contract CommunityTakeover {
    /// @notice Least age of a market before a takeover can be proposed, in seconds: 3 days, counted from its launch
    ///         (`Types.Market.launchTimestamp`).
    uint48 public constant MIN_MARKET_AGE = 3 days;
    /// @notice Least holders' supply for a takeover to be proposed, in token base units (18 decimals): 350 million tokens, 35% of
    ///         the supply a market token mints on one chain.
    uint256 public constant MIN_ELIGIBLE_SUPPLY = 350_000_000 ether;
    /// @notice Share of the holders' supply a proposer must hold unlocked, and locks as a yes vote, in basis points (1/10,000): 2%.
    uint16 public constant PROPOSAL_THRESHOLD_BPS = 200;
    /// @notice Least turnout, yes and no votes together, as a share of the saved holders' supply, in basis points (1/10,000): 35%.
    uint16 public constant QUORUM_BPS = 3_500;
    /// @notice Most proposals a token can have in voting at once.
    uint256 public constant MAX_ACTIVE_PROPOSALS = 5;
    /// @notice Seconds after proposing during which the proposer may cancel, if no one else has voted.
    uint48 public constant CANCEL_WINDOW = 1 hours;

    /// @notice One of a token's `MAX_ACTIVE_PROPOSALS` proposal slots, packed in one storage slot.
    /// @dev `endTime` is the Unix time, in seconds, at which voting on the proposal in the slot ends; `proposalId` is that
    ///      proposal's id. A slot is free once `endTime` has passed, once a later takeover voided its proposal, or once it was
    ///      cleared by `cancel`.
    struct Slot {
        uint48 endTime;
        uint208 proposalId;
    }

    /// @notice A takeover proposal.
    /// @dev `token` is the market's token and `candidate` the proposed manager. `startTime` is the Unix time, in seconds, the
    ///      proposal was made; `endTime` is the Unix time voting ends, inclusive. `eligibleSupply` is the holders' supply when
    ///      the proposal was made (the token's eligible supply without the principal locked in the `CreatorLock` box), in token base units, as are the
    ///      vote totals `yesVotes` and `noVotes`. `accepted` is set once the candidate agrees to serve, `executed` once the
    ///      takeover was carried out, and `canceled` once the proposer canceled. `proposer` made the proposal. `slot` is the
    ///      proposal's index in the token's slots.
    struct Proposal {
        address token;
        address candidate;
        uint48 startTime;
        uint48 endTime;
        uint256 eligibleSupply;
        uint256 yesVotes;
        uint256 noVotes;
        bool accepted;
        bool executed;
        bool canceled;
        address proposer;
        uint8 slot;
    }

    /// @notice The market registry, read for each market's launch time and module.
    MarketCore public immutable marketCore;
    /// @notice The creator lock whose per-market box is left out of the holders' supply. Zero when there is none.
    CreatorLock public immutable creatorLock;
    /// @notice How long voting lasts, in seconds.
    uint48 public immutable votingPeriod;
    /// @notice How long after voting ends a passed proposal can be executed, in seconds.
    uint48 public immutable executionWindow;
    /// @notice How long a proposer waits between proposals on the same token, in seconds.
    uint48 public immutable proposerCooldown;

    /// @notice Every proposal, by id. Ids start at 1.
    mapping(uint256 id => Proposal proposal) public proposals;
    /// @notice Tokens a voter has locked as yes votes on a proposal, in token base units.
    mapping(uint256 id => mapping(address voter => uint256 amount)) public yesLocked;
    /// @notice Tokens a voter has locked as no votes on a proposal, in token base units.
    mapping(uint256 id => mapping(address voter => uint256 amount)) public noLocked;
    /// @notice Unix time from which a proposer may propose again on a token.
    mapping(address token => mapping(address proposer => uint48 time)) public nextProposalAt;
    /// @notice Unix time of a token's last executed takeover. Proposals made at or before it are void.
    mapping(address token => uint48 time) public lastTakeover;
    /// @notice Number of proposals ever made, which is also the latest id.
    uint256 public proposalCount;

    /// @dev Each token's proposal slots, which bound how many of its proposals are in voting at once.
    mapping(address token => Slot[MAX_ACTIVE_PROPOSALS]) private _slots;
    /// @dev Ids of every proposal made on a token, oldest first.
    mapping(address token => uint256[] ids) private _tokenProposals;

    /// @notice A takeover was proposed.
    /// @param id The new proposal's id.
    /// @param token The market's token.
    /// @param candidate The proposed manager.
    /// @param proposer The account that proposed.
    /// @param startTime Unix time, in seconds, the proposal was made.
    /// @param endTime Unix time, in seconds, voting ends.
    event Proposed(
        uint256 indexed id, address indexed token, address indexed candidate, address proposer, uint48 startTime, uint48 endTime
    );
    /// @notice Votes were cast and locked.
    /// @param id The proposal.
    /// @param voter The voter.
    /// @param support True for yes, false for no.
    /// @param amount Votes cast, in token base units.
    event Voted(uint256 indexed id, address indexed voter, bool support, uint256 amount);
    /// @notice The candidate agreed to serve if the proposal passes.
    /// @param id The proposal.
    /// @param candidate The candidate.
    event Accepted(uint256 indexed id, address indexed candidate);
    /// @notice A takeover was executed and the market's manager replaced.
    /// @param id The proposal.
    /// @param token The market's token.
    /// @param manager The new manager.
    event Executed(uint256 indexed id, address indexed token, address indexed manager);
    /// @notice A voter took back their votes on a finished proposal.
    /// @param id The proposal.
    /// @param voter The voter.
    /// @param amount Votes withdrawn, in token base units.
    event Withdrawn(uint256 indexed id, address indexed voter, uint256 amount);
    /// @notice The proposer canceled a proposal.
    /// @param id The proposal.
    event Canceled(uint256 indexed id);

    /// @notice Thrown when the token has no market, no module or no manager, or does not use this contract for takeover.
    error NotTakeoverMarket();
    /// @notice Thrown when the proposer holds less than the threshold unlocked, or a vote is zero or above the voter's voting power.
    error NotEnoughVotes();
    /// @notice Thrown when voting, accepting or canceling is no longer possible on a proposal.
    error VotingClosed();
    /// @notice Thrown when the candidate is not valid, or someone other than the candidate tries to accept.
    error NotCandidate();
    /// @notice Thrown when a proposal cannot be executed, withdrawn from or canceled yet or any more, when a takeover is proposed
    ///         in the second another was executed, or on a zero constructor period.
    error NotReady();
    /// @notice Thrown when a proposer proposes again on a token before `nextProposalAt`.
    error ProposerCooldown();
    /// @notice Thrown when all of a token's proposal slots are in voting.
    error TooManyProposals();
    /// @notice Thrown when the caller has no votes to withdraw from the proposal.
    error NothingToWithdraw();
    /// @notice Thrown when a takeover is proposed less than `MIN_MARKET_AGE` after the market's launch.
    error MarketTooYoung();
    /// @notice Thrown when a takeover is proposed while the holders' supply is below `MIN_ELIGIBLE_SUPPLY`.
    error ElectorateTooSmall();
    /// @notice Thrown when a takeover is proposed or executed while the market's pool manager is unlocked.
    error PoolManagerUnlocked();

    /// @notice Creates the takeover contract with its fixed voting settings.
    /// @dev Reverts with `NotReady` when `votingPeriod_` or `executionWindow_` is zero.
    /// @param marketCore_ The market registry.
    /// @param creatorLock_ The creator lock, or zero for none.
    /// @param votingPeriod_ Voting length, in seconds. Must not be zero.
    /// @param executionWindow_ Execution window, in seconds. Must not be zero.
    /// @param proposerCooldown_ Wait between one proposer's proposals on a token, in seconds.
    constructor(MarketCore marketCore_, CreatorLock creatorLock_, uint48 votingPeriod_, uint48 executionWindow_, uint48 proposerCooldown_) {
        if (votingPeriod_ == 0 || executionWindow_ == 0) revert NotReady();
        marketCore = marketCore_;
        creatorLock = creatorLock_;
        votingPeriod = votingPeriod_;
        executionWindow = executionWindow_;
        proposerCooldown = proposerCooldown_;
    }

    /// @notice Proposes `candidate` as the market's new manager. The proposer's threshold stake is locked as their yes vote.
    /// @dev Anyone holding at least `PROPOSAL_THRESHOLD_BPS` of the holders' supply, unlocked, may propose, once per
    ///      `proposerCooldown` per token. The holders' supply is the token's eligible supply now, without the principal locked in the `CreatorLock` box,
    ///      and stays fixed for the proposal. The candidate must not be zero, the token or the current manager. A proposer who
    ///      nominates themselves has accepted at once. Takes a free slot or reverts with `TooManyProposals`. Reverts with
    ///      `NotTakeoverMarket` when the token has no market, no module or no manager or does not use this contract for
    ///      takeover, `MarketTooYoung` until `MIN_MARKET_AGE` after the market's launch, `ProposerCooldown` before
    ///      `nextProposalAt`, `NotReady` in the second a takeover of the token was executed, `ElectorateTooSmall` while the
    ///      holders' supply is below `MIN_ELIGIBLE_SUPPLY`, and `NotEnoughVotes` when the proposer's unlocked balance is below
    ///      the threshold.
    /// @param token The market's token.
    /// @param candidate The proposed manager.
    /// @return id The new proposal's id.
    function propose(address token, address candidate) external returns (uint256 id) {
        Types.Market memory market = marketCore.market(token);
        // An unknown token has no module and a zero launch time.
        if (market.module == address(0) || market.launchTimestamp == 0) revert NotTakeoverMarket();
        if (RewardBase(token).takeover() != address(this) || IManagedModule(market.module).market() != token) revert NotTakeoverMarket();
        address currentManager = IManagedModule(market.module).manager();
        if (currentManager == address(0)) revert NotTakeoverMarket();
        if (candidate == address(0) || candidate == token || candidate == currentManager) revert NotCandidate();

        uint48 now_ = uint48(block.timestamp);
        // A market in its first days has no settled community: whoever bought first would be the whole vote.
        if (block.timestamp < uint256(market.launchTimestamp) + MIN_MARKET_AGE) revert MarketTooYoung();
        if (now_ < nextProposalAt[token][msg.sender]) revert ProposerCooldown();
        nextProposalAt[token][msg.sender] = now_ + proposerCooldown;

        // A proposal made in the second of a takeover would be void at once (it is not later than the takeover), yet hold a slot
        // and start the proposer's cooldown.
        if (now_ <= lastTakeover[token]) revert NotReady();
        _requireLocked(market.adapter);
        uint256 eligible = _holdersSupply(token);
        // When most of the supply sits in the pool, the threshold and quorum would be shares of too few tokens.
        if (eligible < MIN_ELIGIBLE_SUPPLY) revert ElectorateTooSmall();
        uint256 threshold = eligible * PROPOSAL_THRESHOLD_BPS / Types.BPS;
        if (threshold == 0 || _votingPower(token, msg.sender) < threshold) revert NotEnoughVotes();

        uint8 slot = _freeSlot(token);
        uint48 endTime = now_ + votingPeriod;
        id = ++proposalCount;
        _slots[token][slot] = Slot(endTime, uint208(id));
        _tokenProposals[token].push(id);

        Proposal storage proposal = proposals[id];
        proposal.token = token;
        proposal.candidate = candidate;
        proposal.startTime = now_;
        proposal.endTime = endTime;
        proposal.eligibleSupply = eligible;
        proposal.yesVotes = threshold;
        proposal.proposer = msg.sender;
        proposal.slot = slot;
        yesLocked[id][msg.sender] = threshold;
        RewardBase(token).lock(msg.sender, threshold);

        emit Proposed(id, token, candidate, msg.sender, now_, endTime);
        emit Voted(id, msg.sender, true, threshold);

        if (candidate == msg.sender) {
            proposal.accepted = true;
            emit Accepted(id, candidate);
        }
    }

    /// @notice Casts `amount` votes for or against a proposal and locks that many tokens until the proposal is finished.
    /// @dev Anyone with voting power, until `endTime` inclusive. Voting power is the voter's balance now, less what the voter has
    ///      locked on this and every other proposal of the token; tokens received after the proposal was made count. A voter may
    ///      vote several times and on both sides. Reverts with `VotingClosed` on a missing, canceled, executed, ended or voided
    ///      proposal, and with `NotEnoughVotes` when `amount` is zero or above the voter's voting power.
    /// @param id The proposal.
    /// @param support True for yes, false for no.
    /// @param amount Votes to cast, in token base units.
    function vote(uint256 id, bool support, uint256 amount) external {
        Proposal storage proposal = proposals[id];
        address token = proposal.token;
        if (token == address(0) || proposal.canceled || proposal.executed || block.timestamp > proposal.endTime) revert VotingClosed();
        if (proposal.startTime <= lastTakeover[token]) revert VotingClosed();
        if (amount == 0 || amount > _votingPower(token, msg.sender)) revert NotEnoughVotes();
        if (support) {
            yesLocked[id][msg.sender] += amount;
            proposal.yesVotes += amount;
        } else {
            noLocked[id][msg.sender] += amount;
            proposal.noVotes += amount;
        }
        RewardBase(token).lock(msg.sender, amount);
        emit Voted(id, msg.sender, support, amount);
    }

    /// @notice The candidate agrees to become manager if the proposal passes. A proposal cannot pass without it.
    /// @dev Only the candidate, until `endTime` inclusive, on a proposal that is not canceled or voided. Reverts with
    ///      `NotCandidate` for another caller and `VotingClosed` otherwise.
    /// @param id The proposal.
    function accept(uint256 id) external {
        Proposal storage proposal = proposals[id];
        if (msg.sender != proposal.candidate) revert NotCandidate();
        if (proposal.canceled || block.timestamp > proposal.endTime || proposal.startTime <= lastTakeover[proposal.token]) {
            revert VotingClosed();
        }
        proposal.accepted = true;
        emit Accepted(id, msg.sender);
    }

    /// @notice Makes a passed proposal's candidate the market's manager.
    /// @dev Anyone may call, after `endTime` and within `executionWindow`, once. The proposal must be accepted, meet quorum and
    ///      have more yes than no votes, and must not be voided by an earlier takeover. Quorum is checked here against the larger
    ///      of the saved holders' supply and the holders' supply now. Records the takeover time, which voids every other proposal
    ///      on the token made at or before it. Reverts with `NotReady` when the proposal cannot be executed, with
    ///      `NotTakeoverMarket` when the market no longer has a manager, and with `PoolManagerUnlocked` while the market's pool
    ///      manager is unlocked.
    /// @param id The proposal.
    function execute(uint256 id) external {
        Proposal storage proposal = proposals[id];
        address token = proposal.token;
        if (token == address(0) || proposal.executed || proposal.canceled || !_passed(proposal)) revert NotReady();
        if (block.timestamp <= proposal.endTime || block.timestamp > uint256(proposal.endTime) + executionWindow) revert NotReady();
        if (proposal.startTime <= lastTakeover[token]) revert NotReady();
        Types.Market memory market = marketCore.market(token);
        _requireLocked(market.adapter);
        // A holders' supply pushed down when the proposal was made, by parking tokens in the pool manager for that moment, would
        // otherwise lower the turnout needed for good.
        uint256 live = _holdersSupply(token);
        if (live > proposal.eligibleSupply && (proposal.yesVotes + proposal.noVotes) * Types.BPS < live * QUORUM_BPS) {
            revert NotReady();
        }
        address mod = market.module;
        if (mod == address(0) || IManagedModule(mod).manager() == address(0)) revert NotTakeoverMarket();
        proposal.executed = true;
        lastTakeover[token] = uint48(block.timestamp);
        IManagedModule(mod).setManagerFromTakeover(proposal.candidate);
        emit Executed(id, token, proposal.candidate);
    }

    /// @notice Unlocks the caller's votes on a finished proposal.
    /// @dev A proposal is finished once it is canceled, executed, voided by a later takeover, failed, or past its execution
    ///      window. Every proposal finishes at the latest when its execution window ends, so no lock outlasts it. Reverts with
    ///      `NotReady` before that and `NothingToWithdraw` when the caller has no votes on it.
    /// @param id The proposal.
    /// @return amount Tokens unlocked, in token base units.
    function withdraw(uint256 id) external returns (uint256 amount) {
        amount = _withdraw(id);
    }

    /// @notice Unlocks the caller's votes on several finished proposals in one call.
    /// @dev Reverts if any of them cannot be withdrawn from, as `withdraw` does.
    /// @param ids The proposals.
    /// @return totalAmount Tokens unlocked, in token base units.
    function withdrawMany(uint256[] calldata ids) external returns (uint256 totalAmount) {
        for (uint256 i; i < ids.length; ++i) {
            totalAmount += _withdraw(ids[i]);
        }
    }

    /// @notice Cancels a proposal and frees its slot.
    /// @dev Only the proposer, within `CANCEL_WINDOW` of proposing, and only while no one else has voted: all yes votes must be the
    ///      proposer's own and there must be no no votes. The proposer then withdraws as usual. Reverts with `VotingClosed` after
    ///      the window or after voting ended, and with `NotReady` in every other refused case.
    /// @param id The proposal.
    function cancel(uint256 id) external {
        Proposal storage proposal = proposals[id];
        if (msg.sender != proposal.proposer || proposal.canceled || proposal.executed) revert NotReady();
        // `endTime - votingPeriod` is when the proposal was made.
        if (block.timestamp > uint256(proposal.endTime) - votingPeriod + CANCEL_WINDOW || block.timestamp > proposal.endTime) {
            revert VotingClosed();
        }
        if (proposal.yesVotes != yesLocked[id][msg.sender] || proposal.noVotes != 0) revert NotReady();
        proposal.canceled = true;
        // A slot whose proposal a takeover voided can already hold a newer proposal; only clear it while it is still this one's.
        if (_slots[proposal.token][proposal.slot].proposalId == id) _slots[proposal.token][proposal.slot] = Slot(0, 0);
        emit Canceled(id);
    }

    /// @notice Whether a takeover of `token` may still be decided: some proposal is still in voting, or has passed and can still be
    ///         executed. The market module refuses a renounce while this is true.
    /// @dev Canceled, executed and voided proposals, and ones that failed their vote, do not count, so proposing and canceling
    ///      cannot hold a renounce back. Walks the token's proposals newest first and stops at the first whose execution window is
    ///      over: every proposal lasts the same, so all older ones are over too.
    /// @param token The market's token.
    /// @return True while a proposal may still be voted on or executed.
    function takeoverPending(address token) external view returns (bool) {
        uint256[] storage ids = _tokenProposals[token];
        uint48 last = lastTakeover[token];
        for (uint256 i = ids.length; i != 0; --i) {
            Proposal storage p = proposals[ids[i - 1]];
            if (block.timestamp > uint256(p.endTime) + executionWindow) break;
            if (p.canceled || p.executed || p.startTime <= last) continue;
            if (block.timestamp <= p.endTime || _passed(p)) return true;
        }
        return false;
    }

    // ---- Per-token views, read by ProfileLens ----

    /// @notice Number of proposals ever made on `token`.
    /// @param token The market's token.
    /// @return The count.
    function tokenProposalCount(address token) external view returns (uint256) {
        return _tokenProposals[token].length;
    }

    /// @notice The id of the `index`-th proposal made on `token`, oldest first.
    /// @dev Reverts when `index` is not below `tokenProposalCount(token)`.
    /// @param token The market's token.
    /// @param index Zero-based position.
    /// @return The proposal id.
    function tokenProposalAt(address token, uint256 index) external view returns (uint256) {
        return _tokenProposals[token][index];
    }

    /// @notice The proposals on `token` that are still in voting: not ended, canceled, executed or voided by a takeover.
    /// @param token The market's token.
    /// @return ids The proposal ids, in slot order.
    function activeProposalIds(address token) external view returns (uint256[] memory ids) {
        Slot[MAX_ACTIVE_PROPOSALS] storage slots = _slots[token];
        uint256[] memory found = new uint256[](MAX_ACTIVE_PROPOSALS);
        uint256 count;
        uint48 last = lastTakeover[token];
        for (uint256 i; i < MAX_ACTIVE_PROPOSALS; ++i) {
            Slot memory s = slots[i];
            if (s.proposalId == 0 || s.endTime < block.timestamp) continue;
            Proposal storage p = proposals[s.proposalId];
            if (p.canceled || p.executed || p.startTime <= last) continue;
            found[count++] = s.proposalId;
        }
        ids = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            ids[i] = found[i];
        }
    }

    /// @dev Clears the caller's yes and no votes on a finished proposal and unlocks that many tokens. Shared by `withdraw` and
    ///      `withdrawMany`.
    function _withdraw(uint256 id) private returns (uint256 amount) {
        Proposal storage proposal = proposals[id];
        if (proposal.token == address(0) || !_finished(proposal)) revert NotReady();
        amount = yesLocked[id][msg.sender] + noLocked[id][msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        delete yesLocked[id][msg.sender];
        delete noLocked[id][msg.sender];
        RewardBase(proposal.token).unlock(msg.sender, amount);
        emit Withdrawn(id, msg.sender, amount);
    }

    /// @dev The index of the first slot whose voting has ended or whose proposal a later takeover voided. Reverts with
    ///      `TooManyProposals` when every slot is in use. Slots of canceled proposals are
    ///      cleared, so they are free at once. Votes locked on a voided proposal stay withdrawable through `withdraw`.
    function _freeSlot(address token) private view returns (uint8) {
        Slot[MAX_ACTIVE_PROPOSALS] storage slots = _slots[token];
        uint48 last = lastTakeover[token];
        for (uint8 i; i < MAX_ACTIVE_PROPOSALS; ++i) {
            Slot memory s = slots[i];
            if (s.endTime < block.timestamp) return i;
            if (proposals[s.proposalId].startTime <= last) return i;
        }
        revert TooManyProposals();
    }

    /// @dev The holders' supply: the token's eligible supply without the principal still locked in the market's `CreatorLock`
    ///      box. The creator's locked tokens count as eligible supply but cannot vote, so they would only raise the threshold and
    ///      quorum. Only the unclaimed principal (`amount - claimed`, capped at the box's balance) is left out: tokens sent to
    ///      the box beyond it can be taken out by the creator at any time, so they are counted as holders' supply.
    function _holdersSupply(address token) private view returns (uint256 eligible) {
        eligible = RewardBase(token).eligibleSupply();
        if (address(creatorLock) != address(0)) {
            address box = creatorLock.boxFor(token);
            if (box.code.length != 0) {
                CreatorLockBox lockBox = CreatorLockBox(payable(box));
                uint256 locked = uint256(lockBox.amount()) - lockBox.claimed();
                uint256 boxBal = RewardBase(token).balanceOf(box);
                if (locked > boxBal) locked = boxBal;
                eligible = eligible > locked ? eligible - locked : 0;
            }
        }
    }

    /// @dev Reverts with `PoolManagerUnlocked` while the pool manager of the market's adapter is unlocked. Inside an unlock anyone
    ///      can move the token in or out of the pool manager and back before it locks, which changes the holders' supply for that
    ///      moment only.
    function _requireLocked(address adapter) private view {
        address manager = IPoolManagerSource(adapter).poolManager();
        if (IExttload(manager).exttload(Lock.IS_UNLOCKED_SLOT) != bytes32(0)) revert PoolManagerUnlocked();
    }

    /// @dev The account's balance now, less what it has locked behind votes on any proposal of the token. Zero for an excluded
    ///      address. Each vote locks the tokens it uses, so the same tokens cannot vote twice at once, on this or another
    ///      proposal, and cannot be sold or lent back while they count.
    function _votingPower(address token, address account) private view returns (uint256) {
        RewardBase rewardToken = RewardBase(token);
        if (rewardToken.rewardExcluded(account)) return 0;
        return rewardToken.balanceOf(account) - rewardToken.lockedOf(account);
    }

    /// @dev Accepted by the candidate, turnout at least `QUORUM_BPS` of the saved holders' supply, and strictly more yes than no
    ///      votes.
    function _passed(Proposal storage proposal) private view returns (bool) {
        uint256 votes = proposal.yesVotes + proposal.noVotes;
        return proposal.accepted && votes * Types.BPS >= proposal.eligibleSupply * QUORUM_BPS && proposal.yesVotes > proposal.noVotes;
    }

    /// @dev True once votes can be withdrawn: the proposal can no longer be voted on or executed.
    function _finished(Proposal storage proposal) private view returns (bool) {
        if (proposal.canceled || proposal.executed) return true;
        if (proposal.startTime <= lastTakeover[proposal.token]) return true;
        if (block.timestamp <= proposal.endTime) return false;
        return !_passed(proposal) || block.timestamp > uint256(proposal.endTime) + executionWindow;
    }
}
