// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Votes.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title GrantToken
 * @notice Governance token for the Grant Stream DAO.
 *         Uses ERC20Votes for on-chain vote-weight checkpointing.
 *         Every transfer automatically updates the checkpoint history,
 *         so `getPastVotes(account, timepoint)` is always available.
 *
 * Security notes:
 *  - Holders MUST self-delegate (or delegate to another address) before
 *    their balance counts as voting power.  This is standard ERC20Votes
 *    behaviour and prevents silent power accumulation.
 *  - Flash-loan attacks are impossible: `getPastVotes` only reads
 *    checkpoints from *past* blocks/timestamps, never the current one.
 */
contract GrantToken is ERC20Votes, ERC20Permit, Ownable {
    constructor(
        address initialOwner
    )
        ERC20("Grant Stream Token", "GST")
        ERC20Permit("Grant Stream Token")
        Ownable(initialOwner)
    {}

    // ─── Owner-only mint (DAO treasury / test setup) ──────────────────────────

    function mint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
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
