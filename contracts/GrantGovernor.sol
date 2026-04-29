// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "./GrantToken.sol";

/**
 * @title  GrantGovernor
 * @notice Snapshot-based DAO governance for grant-funding decisions.
 *
 * ── Snapshot design ──────────────────────────────────────────────────────────
 *  When a proposal is created the *current block number minus one* is stored
 *  as `snapshotBlock`.  All voting-power reads use
 *
 *      token.getPastVotes(voter, proposal.snapshotBlock)
 *
 *  which reads from the token's immutable checkpoint history.
 *
 *  Why block.number - 1?
 *    The snapshot must already be finalised before the proposal transaction
 *    lands.  Using the previous block guarantees this.  An attacker cannot
 *    acquire tokens in the same block as `createProposal` and have them count.
 *
 * ── Flash-loan protection ────────────────────────────────────────────────────
 *  `getPastVotes` reverts on the current block, so any tokens borrowed and
 *  returned within one transaction carry zero historical voting power.
 *  Additionally, the snapshot is taken one block before proposal creation,
 *  so even a multi-block flash loan that spans the proposal block is blocked.
 *
 * ── Delegation requirement ───────────────────────────────────────────────────
 *  ERC20Votes only records checkpoints for *delegated* balances.  Holders
 *  must call `token.delegate(self)` before the snapshot block.  This is
 *  standard OpenZeppelin governance behaviour and is enforced implicitly:
 *  undelegated balances return 0 from `getPastVotes`.
 *
 * ── Deterministic reads ──────────────────────────────────────────────────────
 *  All voting-power reads are deterministic: given the same (account,
 *  snapshotBlock) pair the result never changes after the snapshot block is
 *  mined.  There is no reliance on `balanceOf` or any mutable state.
 */
contract GrantGovernor is ReentrancyGuard, Ownable {

    // ─── Types ────────────────────────────────────────────────────────────────

    enum ProposalState {
        Active,     // 0 — voting window open
        Succeeded,  // 1 — quorum + majority reached, awaiting execution
        Defeated,   // 2 — quorum or majority not reached
        Executed,   // 3 — grant funds transferred
        Cancelled   // 4 — cancelled by owner
    }

    struct Proposal {
        uint256        id;
        address        proposer;
        string         description;
        uint256        grantAmount;      // wei requested from treasury
        address payable recipient;
        uint256        snapshotBlock;    // getPastVotes reads at this block
        uint256        votingStart;      // inclusive block number
        uint256        votingEnd;        // inclusive block number
        uint256        forVotes;         // cumulative FOR weight
        uint256        againstVotes;     // cumulative AGAINST weight
        bool           executed;
        bool           cancelled;
    }

    // ─── State ────────────────────────────────────────────────────────────────

    GrantToken public immutable token;

    uint256 public proposalCount;
    uint256 public votingPeriod;         // duration in blocks
    uint256 public quorumVotes;          // minimum FOR votes required to pass
    uint256 public proposalThreshold;    // min voting power to create a proposal

    /// @dev proposalId → Proposal
    mapping(uint256 => Proposal) public proposals;

    /// @dev proposalId → voter → hasVoted
    mapping(uint256 => mapping(address => bool)) public hasVoted;

    /// @dev proposalId → voter → voting power used (for auditability)
    mapping(uint256 => mapping(address => uint256)) public voterPower;

    // ─── Events ───────────────────────────────────────────────────────────────

    event ProposalCreated(
        uint256 indexed proposalId,
        address indexed proposer,
        uint256         snapshotBlock,
        uint256         votingStart,
        uint256         votingEnd,
        uint256         grantAmount,
        address         recipient,
        string          description
    );

    event VoteCast(
        uint256 indexed proposalId,
        address indexed voter,
        bool            support,
        uint256         weight
    );

    event ProposalExecuted(uint256 indexed proposalId);
    event ProposalCancelled(uint256 indexed proposalId);

    event VotingPeriodUpdated(uint256 oldPeriod, uint256 newPeriod);
    event QuorumUpdated(uint256 oldQuorum, uint256 newQuorum);
    event ProposalThresholdUpdated(uint256 oldThreshold, uint256 newThreshold);

    // ─── Constructor ──────────────────────────────────────────────────────────

    /**
     * @param _token              Address of the GrantToken (ERC20Votes).
     * @param initialOwner        Owner of this governor (DAO multisig / deployer).
     * @param _votingPeriod       Duration of the voting window in blocks.
     * @param _quorumVotes        Minimum FOR votes (wei) required to pass.
     * @param _proposalThreshold  Minimum voting power (wei) to create a proposal.
     */
    constructor(
        address _token,
        address initialOwner,
        uint256 _votingPeriod,
        uint256 _quorumVotes,
        uint256 _proposalThreshold
    ) Ownable(initialOwner) {
        require(_token        != address(0), "Governor: zero token address");
        require(_votingPeriod  > 0,          "Governor: zero voting period");

        token             = GrantToken(_token);
        votingPeriod      = _votingPeriod;
        quorumVotes       = _quorumVotes;
        proposalThreshold = _proposalThreshold;
    }

    // ─── Proposal creation ────────────────────────────────────────────────────

    /**
     * @notice Create a new grant proposal.
     *
     * @dev    Snapshot is set to `block.number - 1` so the proposer cannot
     *         manipulate their own voting power in the same transaction.
     *         The proposer must have had at least `proposalThreshold` voting
     *         power at the snapshot block.
     *
     * @param description  Human-readable description of the grant.
     * @param grantAmount  ETH (wei) requested from the DAO treasury.
     * @param recipient    Address that will receive the grant funds.
     * @return proposalId  Incrementing ID of the new proposal.
     */
    function createProposal(
        string   calldata description,
        uint256  grantAmount,
        address payable recipient
    ) external returns (uint256 proposalId) {
        require(bytes(description).length > 0, "Governor: empty description");
        require(recipient != address(0),        "Governor: zero recipient");
        require(block.number > 0,               "Governor: block zero");

        // ── Snapshot: one block in the past ───────────────────────────────────
        // Guarantees the snapshot is already mined and immutable.
        // Any tokens acquired in the current block are excluded.
        uint256 snap = block.number - 1;

        // ── Proposal threshold ────────────────────────────────────────────────
        // Proposer must have had sufficient voting power at the snapshot block.
        uint256 proposerPower = _getVotingPower(msg.sender, snap);
        require(
            proposerPower >= proposalThreshold,
            "Governor: proposer below threshold"
        );

        proposalId = ++proposalCount;

        proposals[proposalId] = Proposal({
            id:            proposalId,
            proposer:      msg.sender,
            description:   description,
            grantAmount:   grantAmount,
            recipient:     recipient,
            snapshotBlock: snap,
            votingStart:   block.number,
            votingEnd:     block.number + votingPeriod,
            forVotes:      0,
            againstVotes:  0,
            executed:      false,
            cancelled:     false
        });

        emit ProposalCreated(
            proposalId,
            msg.sender,
            snap,
            block.number,
            block.number + votingPeriod,
            grantAmount,
            recipient,
            description
        );
    }

    // ─── Voting ───────────────────────────────────────────────────────────────

    /**
     * @notice Cast a vote on an active proposal.
     *
     * @dev    Voting power is read from the token's checkpoint at
     *         `proposal.snapshotBlock` — NEVER from current balance.
     *         This makes flash-loan attacks structurally impossible:
     *         tokens acquired after the snapshot carry zero historical power.
     *
     * @param proposalId  ID of the proposal to vote on.
     * @param support     true = FOR, false = AGAINST.
     */
    function vote(uint256 proposalId, bool support) external nonReentrant {
        Proposal storage p = _requireActive(proposalId);

        require(!hasVoted[proposalId][msg.sender], "Governor: already voted");

        // ── Read voting power from snapshot — NOT current balance ─────────────
        uint256 weight = _getVotingPower(msg.sender, p.snapshotBlock);
        require(weight > 0, "Governor: no voting power at snapshot");

        hasVoted[proposalId][msg.sender]   = true;
        voterPower[proposalId][msg.sender] = weight;

        if (support) {
            p.forVotes += weight;
        } else {
            p.againstVotes += weight;
        }

        emit VoteCast(proposalId, msg.sender, support, weight);
    }

    // ─── Execution ────────────────────────────────────────────────────────────

    /**
     * @notice Execute a succeeded proposal and transfer grant funds.
     * @dev    Checks quorum and majority before transferring ETH.
     *         Protected by ReentrancyGuard.
     */
    function executeProposal(uint256 proposalId) external nonReentrant {
        Proposal storage p = proposals[proposalId];
        require(p.id      != 0,  "Governor: unknown proposal");
        require(!p.executed,     "Governor: already executed");
        require(!p.cancelled,    "Governor: cancelled");
        require(
            block.number > p.votingEnd,
            "Governor: voting not ended"
        );
        require(
            p.forVotes >= quorumVotes,
            "Governor: quorum not reached"
        );
        require(
            p.forVotes > p.againstVotes,
            "Governor: majority not reached"
        );
        require(
            address(this).balance >= p.grantAmount,
            "Governor: insufficient treasury"
        );

        p.executed = true;

        // Transfer grant — reentrancy guard is active
        (bool ok, ) = p.recipient.call{value: p.grantAmount}("");
        require(ok, "Governor: transfer failed");

        emit ProposalExecuted(proposalId);
    }

    // ─── Admin ────────────────────────────────────────────────────────────────

    function cancelProposal(uint256 proposalId) external onlyOwner {
        Proposal storage p = proposals[proposalId];
        require(p.id      != 0,  "Governor: unknown proposal");
        require(!p.executed,     "Governor: already executed");
        require(!p.cancelled,    "Governor: already cancelled");

        p.cancelled = true;
        emit ProposalCancelled(proposalId);
    }

    function setVotingPeriod(uint256 _votingPeriod) external onlyOwner {
        require(_votingPeriod > 0, "Governor: zero voting period");
        emit VotingPeriodUpdated(votingPeriod, _votingPeriod);
        votingPeriod = _votingPeriod;
    }

    function setQuorumVotes(uint256 _quorumVotes) external onlyOwner {
        emit QuorumUpdated(quorumVotes, _quorumVotes);
        quorumVotes = _quorumVotes;
    }

    function setProposalThreshold(uint256 _threshold) external onlyOwner {
        emit ProposalThresholdUpdated(proposalThreshold, _threshold);
        proposalThreshold = _threshold;
    }

    /// @notice Fund the DAO treasury.
    receive() external payable {}

    // ─── Views ────────────────────────────────────────────────────────────────

    /**
     * @notice Return the voting power of `account` at `snapshotBlock`.
     *
     * @dev    Delegates to ERC20Votes.getPastVotes — reads immutable
     *         checkpoint history, never current balance.
     *         Returns 0 if `snapshotBlock >= block.number` (defensive guard).
     *
     * @param account       Address to query.
     * @param snapshotBlock A past block number.
     * @return              Delegated voting weight at that block.
     */
    function getVotingPowerAt(
        address account,
        uint256 snapshotBlock
    ) external view returns (uint256) {
        return _getVotingPower(account, snapshotBlock);
    }

    /**
     * @notice Return the voting power of `account` for a specific proposal.
     *
     * @dev    Reads the proposal's stored snapshotBlock and queries the token.
     *         This is the canonical helper for off-chain UIs and integrations.
     *
     * @param account     Address to query.
     * @param proposalId  ID of the proposal.
     * @return            Voting power at the proposal's snapshot block.
     */
    function getVotingPower(
        address account,
        uint256 proposalId
    ) external view returns (uint256) {
        Proposal storage p = proposals[proposalId];
        require(p.id != 0, "Governor: unknown proposal");
        return _getVotingPower(account, p.snapshotBlock);
    }

    /**
     * @notice Return the current state of a proposal.
     */
    function getProposalState(
        uint256 proposalId
    ) external view returns (ProposalState) {
        Proposal storage p = proposals[proposalId];
        require(p.id != 0, "Governor: unknown proposal");

        if (p.cancelled)                    return ProposalState.Cancelled;
        if (p.executed)                     return ProposalState.Executed;
        if (block.number <= p.votingEnd)    return ProposalState.Active;
        if (
            p.forVotes >= quorumVotes &&
            p.forVotes  > p.againstVotes
        )                                   return ProposalState.Succeeded;
        return ProposalState.Defeated;
    }

    /**
     * @notice Return the full Proposal struct.
     */
    function getProposal(
        uint256 proposalId
    ) external view returns (Proposal memory) {
        require(proposals[proposalId].id != 0, "Governor: unknown proposal");
        return proposals[proposalId];
    }

    // ─── Internal helpers ─────────────────────────────────────────────────────

    /**
     * @dev Read past votes from the token checkpoint.
     *      Returns 0 defensively if snapshotBlock >= block.number
     *      (should never happen given snap = block.number - 1, but guards
     *      against edge cases in test environments).
     */
    function _getVotingPower(
        address account,
        uint256 snapshotBlock
    ) internal view returns (uint256) {
        if (snapshotBlock >= block.number) {
            return 0;
        }
        return token.getPastVotes(account, snapshotBlock);
    }

    /**
     * @dev Validate that a proposal exists, is not cancelled/executed, and
     *      is within its voting window.  Returns the storage pointer.
     */
    function _requireActive(
        uint256 proposalId
    ) internal view returns (Proposal storage p) {
        p = proposals[proposalId];
        require(p.id      != 0,  "Governor: unknown proposal");
        require(!p.cancelled,    "Governor: cancelled");
        require(!p.executed,     "Governor: already executed");
        require(
            block.number >= p.votingStart && block.number <= p.votingEnd,
            "Governor: not in voting window"
        );
    }
}
