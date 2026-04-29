// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Votes.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title  GrantToken
 * @notice Governance token for the Grant Stream DAO.
 *
 * ── Checkpoint design ────────────────────────────────────────────────────────
 *  Inherits ERC20Votes which writes a checkpoint on every balance-changing
 *  operation (_mint, _burn, transfer, transferFrom).  The checkpoint stores
 *  the delegated voting weight at the block the operation was included in.
 *
 *  `getPastVotes(account, blockNumber)` performs a binary search over those
 *  checkpoints and returns the weight at any *past* block.  It reverts if
 *  `blockNumber >= block.number`, making flash-loan attacks structurally
 *  impossible: tokens acquired in the current block have no past checkpoint.
 *
 * ── Delegation requirement ───────────────────────────────────────────────────
 *  ERC20Votes only counts *delegated* balances.  A holder must call
 *  `delegate(self)` (or delegate to another address) before the snapshot
 *  block for their balance to appear in `getPastVotes`.  This is intentional:
 *  it prevents silent power accumulation by passive holders.
 *
 * ── Security notes ───────────────────────────────────────────────────────────
 *  - Minting is owner-only (DAO treasury / test setup).
 *  - No burn function is exposed publicly; add one only if governance requires.
 *  - ERC20Permit enables gasless approvals (EIP-2612).
 */
contract GrantToken is ERC20Votes, ERC20Permit, Ownable {

    // ─── Events ───────────────────────────────────────────────────────────────

    /// @notice Emitted when new tokens are minted.
    event TokensMinted(address indexed to, uint256 amount);

    // ─── Constructor ──────────────────────────────────────────────────────────

    constructor(
        address initialOwner
    )
        ERC20("Grant Stream Token", "GST")
        ERC20Permit("Grant Stream Token")
        Ownable(initialOwner)
    {}

    // ─── Owner-only mint ──────────────────────────────────────────────────────

    /**
     * @notice Mint `amount` tokens to `to`.
     * @dev    Only callable by the owner (DAO treasury or deployer in tests).
     *         Automatically updates the checkpoint for `to`'s delegate.
     */
    function mint(address to, uint256 amount) external onlyOwner {
        require(to != address(0), "GrantToken: mint to zero address");
        require(amount > 0,       "GrantToken: zero amount");
        _mint(to, amount);
        emit TokensMinted(to, amount);
    }

    // ─── Snapshot helper ──────────────────────────────────────────────────────

    /**
     * @notice Return the voting power of `account` at `blockNumber`.
     * @dev    Thin wrapper around ERC20Votes.getPastVotes for external callers
     *         that want a named entry-point.  Reverts if blockNumber is not
     *         in the past (enforced by ERC20Votes).
     *
     * @param account     The address whose historical voting power is queried.
     * @param blockNumber A past block number (must be < block.number).
     * @return            Delegated voting weight at that block.
     */
    function balanceAt(
        address account,
        uint256 blockNumber
    ) external view returns (uint256) {
        return getPastVotes(account, blockNumber);
    }

    // ─── Required overrides ───────────────────────────────────────────────────

    function _update(
        address from,
        address to,
        uint256 value
    ) internal override(ERC20, ERC20Votes) {
        super._update(from, to, value);
    }

    function nonces(
        address owner
    ) public view override(ERC20Permit, Nonces) returns (uint256) {
        return super.nonces(owner);
    }
}
