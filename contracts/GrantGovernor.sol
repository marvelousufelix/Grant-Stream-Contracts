// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "./GrantToken.sol";

/**
 * @title GrantGovernor
 * @notice Snapshot-based DAO governance for grant funding decisions.
 *
 * ── Snapshot design ──────────────────────────────────────────────────────────
 *  When a proposal is created the *current block number minus one* is stored
 *  as the snapshot block.  All voting-power reads use
 *  `token.getPastVotes(voter, snapshotBlock)`, which reads from the token's
 *  immutable checkpoint history.
 *
 *  Why block - 1?
 *    Using the previous block guarantees the snapshot is already finalised
 *    before the proposal transaction lands.  An attacker cannot acquire tokens
 *    in the same block as `createProposal` and have them count.
 *
 * ── Flash-loan protection ────────────────────────────────────────────────────
 *  `getPastVotes` reverts on the current block, so any tokens borrowed and
 *  returned within one transaction carry zero historical voting power.
 *
 * ── Delegation requirement ───────────────────────────────────────────────────
 *  ERC20Votes only records checkpoints for *delegated* balances.  Holders
 *  must call `token.delegate(self)` before the snapshot block.  This is
 *  standard OpenZeppelin governance behaviour.
 */
contract GrantGovernor is ReentrancyGuard, Ownable {
    // ─── Types ────────────────────────────────────────────────────────────────

    enum ProposalState { Active, Succeeded, Defeated, Executed, Cancelled }

    struct Proposal {
        uint256 id;
        address proposer;
        string  description;
        uint256 grantAmount;      // wei requested
        address payable recipient;
        uint256 snapshotBlock;    // getPastVotes reads at this block
        uint256 votingStart;      // block number
        uint256 votingEnd;        // block number (inclusive)
        uint256 forVotes;
        uint256 againstVotes;
        bool    executed;
        bool    cancelled;
    }

    // ─── State ────────────────────────────────────────────────────────────────

    GrantToken public immutable token;

    uint256 public proposalCount;
    uint256 public votingPeriod;          // blocks
    uint256 public quorumVotes;           // minimum FOR votes to pass
    uint256 public proposalThreshold;     // min voting power to propose

    mapping(uint256 => Proposal)                     public proposals;
    /// @dev proposalId → voter → hasVoted
    mapping(uint256 => mapping(address => bool))     public hasVoted;
    /// @dev proposalId → voter → votingPower used
    mapping(uint256 => mapping(address => uint256))  public voterPower;

    // ─── Events ───────────────────────────────────────────────────────────────

    event ProposalCreated(
        uint256 indexed proposalId,
        address indexed proposer,
        uint256 snapshotBlock,
        uint256 votingStart,
        uint256 votingEnd,
        uint256 grantAmount,
        address recipient,
        string  description
    );

    event VoteCast(
        uint256 indexed proposalId,
        address indexed voter,
        bool    support,
        uint256 weight
    );

    event ProposalExecuted(uint256 indexed proposalId);
    event ProposalCancelled(uint256 indexed proposalId);

    // ─── Constructor ──────────────────────────────────────────────────────────

    constructor(
        address _token,
        address initialOwner,
        uint256 _votingPeriod,
        uint256 _quorumVotes,
        uint256 _proposalThreshold
    ) Ownable(initialOwner) {
        require(_token != address(0), "Governor: zero token address");
        require(_votingPeriod > 0,    "Governor: zero voting period");

        token              = GrantToken(_token);
        votingPeriod       = _votingPeriod;
        quorumVotes        = _quorumVotes;
        proposalThreshold  = _proposalThreshold;
    }

    // ─── Proposal creation ────────────────────────────────────────────────────

    /**
     * @notice Create a new grant proposal.
     * @dev    Snapshot is set to `block.number - 1` so the proposer cannot
     *         manipulate their own voting power in the same transaction.
     *
     * @param description   Human-readable description of the grant.
     * @param grantAmount   ETH (wei) requested from the DAO treasury.
     * @param recipient     Address that will receive the grant funds.
     * @return proposalId   Incrementing ID of the new proposal.
     */
    function createProposal(
        string  calldata description,
        uint256 grantAmount,
        address payable recipient
    ) external returns (uint256 proposalId) {
        require(bytes(description).length > 0, "Governor: empty description");
        require(recipient != address(0),        "Governor: zero recipient");

        // ── Snapshot block ────────────────────────────────────────────────────
        // block.number - 1 ensures the snapshot is already mined and
        // immutable.  Reverts on block 0 (only possible in unit tests that
        // mine no blocks — handled in tests by mining one block first).
        uint256 snap = block.number - 1;

        // ── Proposal threshold check ──────────────────────────────────────────
        // Proposer must have had enough voting power at the snapshot block.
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
     * @dev    Voting power is read from the token's checkpoint at
     *         `proposal.snapshotBlock` — never from current balance.
     *         This makes flash-loan attacks impossible.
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

        hasVoted[proposalId][msg.sender]  = true;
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
     */
    function executeProposal(uint256 proposalId) external nonReentrant {
        Proposal storage p = proposals[proposalId];
        require(p.id != 0,       "Governor: unknown proposal");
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
        require(p.id != 0,    "Governor: unknown proposal");
        require(!p.executed,  "Governor: already executed");
        require(!p.cancelled, "Governor: already cancelled");

        p.cancelled = true;
        emit ProposalCancelled(proposalId);
    }

    function setVotingPeriod(uint256 _votingPeriod) external onlyOwner {
        require(_votingPeriod > 0, "Governor: zero voting period");
        votingPeriod = _votingPeriod;
    }

    function setQuorumVotes(uint256 _quorumVotes) external onlyOwner {
        quorumVotes = _quorumVotes;
    }

    function setProposalThreshold(uint256 _threshold) external onlyOwner {
        proposalThreshold = _threshold;
    }

    /// @notice Fund the DAO treasury.
    receive() external payable {}

    // ─── Views ────────────────────────────────────────────────────────────────

    /**
     * @notice Return the voting power of `account` at `snapshotBlock`.
     * @dev    Delegates to ERC20Votes.getPastVotes — reads immutable
     *         checkpoint history, never current balance.
     */
    function getVotingPowerAt(
        address account,
        uint256 snapshotBlock
    ) external view returns (uint256) {
        return _getVotingPower(account, snapshotBlock);
    }

    function getProposalState(
        uint256 proposalId
    ) external view returns (ProposalState) {
        Proposal storage p = proposals[proposalId];
        require(p.id != 0, "Governor: unknown proposal");

        if (p.cancelled) return ProposalState.Cancelled;
        if (p.executed)  return ProposalState.Executed;
        if (block.number <= p.votingEnd) return ProposalState.Active;
        if (p.forVotes >= quorumVotes && p.forVotes > p.againstVotes) {
            return ProposalState.Succeeded;
        }
        return ProposalState.Defeated;
    }

    function getProposal(
        uint256 proposalId
    ) external view returns (Proposal memory) {
        require(proposals[proposalId].id != 0, "Governor: unknown proposal");
        return proposals[proposalId];
    }

    // ─── Internal helpers ─────────────────────────────────────────────────────

    /**
     * @dev Read past votes from the token checkpoint.
     *      Returns 0 for any account that never delegated.
     */
    function _getVotingPower(
        address account,
        uint256 snapshotBlock
    ) internal view returns (uint256) {
        if (snapshotBlock >= block.number) {
            // Should never happen given snap = block.number - 1, but guard
            // defensively.
            return 0;
        }
        return token.getPastVotes(account, snapshotBlock);
    }

    function _requireActive(
        uint256 proposalId
    ) internal view returns (Proposal storage p) {
        p = proposals[proposalId];
        require(p.id != 0,    "Governor: unknown proposal");
        require(!p.cancelled, "Governor: cancelled");
        require(!p.executed,  "Governor: already executed");
        require(
            block.number >= p.votingStart && block.number <= p.votingEnd,
            "Governor: not in voting window"
        );
    }
}
