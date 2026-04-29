/**
 * GrantGovernor — Snapshot-based voting tests
 *
 * Covers:
 *  1. Snapshot block is recorded at proposal creation
 *  2. Voting power uses snapshot balance, not current balance
 *  3. Increasing balance AFTER snapshot does NOT increase voting power
 *  4. Flash-loan style attack fails (borrow → vote → return in one tx)
 *  5. Zero-balance voter cannot vote
 *  6. Multiple voters, quorum, and execution
 *  7. Double-vote prevention
 *  8. Cancelled proposal cannot be voted on
 *  9. Proposal threshold enforcement
 * 10. Edge: voter with zero delegation has zero power
 */

const { expect }        = require("chai");
const { ethers }        = require("hardhat");
const { mine }          = require("@nomicfoundation/hardhat-network-helpers");

// ─── Constants ────────────────────────────────────────────────────────────────

const VOTING_PERIOD     = 10n;   // blocks
const QUORUM            = ethers.parseEther("100");
const THRESHOLD         = ethers.parseEther("10");
const INITIAL_SUPPLY    = ethers.parseEther("1000000");

// ─── Helpers ──────────────────────────────────────────────────────────────────

/**
 * Deploy a fresh token + governor pair.
 * `owner` receives the full initial supply and is the governor owner.
 */
async function deployFixture() {
  const [owner, alice, bob, carol, attacker, treasury] =
    await ethers.getSigners();

  const Token = await ethers.getContractFactory("GrantToken");
  const token = await Token.deploy(owner.address);

  const Governor = await ethers.getContractFactory("GrantGovernor");
  const governor = await Governor.deploy(
    await token.getAddress(),
    owner.address,
    VOTING_PERIOD,
    QUORUM,
    THRESHOLD
  );

  // Fund the DAO treasury
  await owner.sendTransaction({
    to: await governor.getAddress(),
    value: ethers.parseEther("10"),
  });

  return { token, governor, owner, alice, bob, carol, attacker, treasury };
}

/**
 * Mint tokens to `account`, self-delegate, then mine one block so the
 * checkpoint is in the past before any snapshot is taken.
 */
async function mintAndDelegate(token, owner, account, amount) {
  await token.connect(owner).mint(account.address, amount);
  await token.connect(account).delegate(account.address);
  await mine(1); // checkpoint must be in a past block
}

/**
 * Create a proposal and return its ID + the snapshot block.
 */
async function createProposal(governor, proposer, recipient, description = "Grant proposal") {
  const tx = await governor
    .connect(proposer)
    .createProposal(description, ethers.parseEther("1"), recipient.address);
  const receipt = await tx.wait();
  const event   = receipt.logs
    .map((l) => { try { return governor.interface.parseLog(l); } catch { return null; } })
    .find((e) => e && e.name === "ProposalCreated");
  return {
    proposalId:    event.args.proposalId,
    snapshotBlock: event.args.snapshotBlock,
  };
}

// ─── Test suite ───────────────────────────────────────────────────────────────

describe("GrantGovernor — Snapshot Voting", function () {

  // ── 1. Snapshot block recorded correctly ──────────────────────────────────

  describe("1. Snapshot block", function () {
    it("records snapshotBlock = block.number - 1 at proposal creation", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();
      await mintAndDelegate(token, owner, alice, THRESHOLD);

      const blockBefore = await ethers.provider.getBlockNumber();
      const { snapshotBlock } = await createProposal(governor, alice, treasury);

      // createProposal mines one block, so current block = blockBefore + 1
      // snapshotBlock should be blockBefore (i.e. current - 1)
      expect(snapshotBlock).to.equal(BigInt(blockBefore));
    });

    it("stores snapshotBlock on the proposal struct", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();
      await mintAndDelegate(token, owner, alice, THRESHOLD);

      const { proposalId, snapshotBlock } = await createProposal(governor, alice, treasury);
      const p = await governor.getProposal(proposalId);

      expect(p.snapshotBlock).to.equal(snapshotBlock);
    });
  });

  // ── 2. Voting power uses snapshot balance ─────────────────────────────────

  describe("2. Voting power at snapshot", function () {
    it("uses token balance at snapshot block, not current balance", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();

      const snapshotAmount = ethers.parseEther("200");
      await mintAndDelegate(token, owner, alice, snapshotAmount);

      const { proposalId, snapshotBlock } = await createProposal(governor, alice, treasury);

      // Verify helper returns snapshot power
      const power = await governor.getVotingPowerAt(alice.address, snapshotBlock);
      expect(power).to.equal(snapshotAmount);

      // Cast vote and check forVotes equals snapshot amount
      await governor.connect(alice).vote(proposalId, true);
      const p = await governor.getProposal(proposalId);
      expect(p.forVotes).to.equal(snapshotAmount);
    });
  });

  // ── 3. Post-snapshot balance increase does NOT increase voting power ───────

  describe("3. Post-snapshot balance increase", function () {
    it("minting more tokens after snapshot does NOT increase voting power", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();

      const initialAmount = ethers.parseEther("200");
      await mintAndDelegate(token, owner, alice, initialAmount);

      const { proposalId, snapshotBlock } = await createProposal(governor, alice, treasury);

      // Mint a large amount AFTER the snapshot
      const bonus = ethers.parseEther("999999");
      await token.connect(owner).mint(alice.address, bonus);
      await token.connect(alice).delegate(alice.address); // re-delegate to update checkpoint

      // Voting power at snapshot must still be initialAmount
      const power = await governor.getVotingPowerAt(alice.address, snapshotBlock);
      expect(power).to.equal(initialAmount);

      // Vote and confirm forVotes = initialAmount, not initialAmount + bonus
      await governor.connect(alice).vote(proposalId, true);
      const p = await governor.getProposal(proposalId);
      expect(p.forVotes).to.equal(initialAmount);
      expect(p.forVotes).to.be.lt(initialAmount + bonus);
    });

    it("transferring tokens away after snapshot does NOT reduce voting power", async function () {
      const { token, governor, owner, alice, bob, treasury } = await deployFixture();

      const amount = ethers.parseEther("300");
      await mintAndDelegate(token, owner, alice, amount);
      // Bob needs delegation set up too (even though he won't vote here)
      await token.connect(bob).delegate(bob.address);

      const { proposalId, snapshotBlock } = await createProposal(governor, alice, treasury);

      // Alice transfers all tokens away after snapshot
      await token.connect(alice).transfer(bob.address, amount);

      // Alice's current balance is 0, but snapshot power is still `amount`
      expect(await token.balanceOf(alice.address)).to.equal(0n);
      const power = await governor.getVotingPowerAt(alice.address, snapshotBlock);
      expect(power).to.equal(amount);

      // Alice can still vote with her snapshot power
      await governor.connect(alice).vote(proposalId, true);
      const p = await governor.getProposal(proposalId);
      expect(p.forVotes).to.equal(amount);
    });
  });

  // ── 4. Flash-loan attack fails ────────────────────────────────────────────

  describe("4. Flash-loan attack prevention", function () {
    /**
     * Simulate: attacker borrows tokens in the same block as the proposal
     * creation (or vote), tries to vote, then returns tokens.
     *
     * Because `getPastVotes` only reads *past* blocks, any tokens acquired
     * in the current block carry zero historical voting power.
     *
     * We model this by:
     *  1. Attacker has zero tokens before the snapshot block.
     *  2. Attacker receives tokens AFTER the snapshot (same block or later).
     *  3. Attacker tries to vote — should revert with "no voting power".
     */
    it("attacker with zero balance at snapshot cannot vote", async function () {
      const { token, governor, owner, alice, attacker, treasury } = await deployFixture();

      // Alice is the legitimate proposer
      await mintAndDelegate(token, owner, alice, THRESHOLD);
      const { proposalId, snapshotBlock } = await createProposal(governor, alice, treasury);

      // Attacker had zero tokens at snapshotBlock
      const attackerPowerAtSnapshot = await governor.getVotingPowerAt(
        attacker.address,
        snapshotBlock
      );
      expect(attackerPowerAtSnapshot).to.equal(0n);

      // Attacker acquires tokens AFTER snapshot (flash-loan simulation)
      await token.connect(owner).mint(attacker.address, ethers.parseEther("999999"));
      await token.connect(attacker).delegate(attacker.address);

      // Attempt to vote — must revert
      await expect(
        governor.connect(attacker).vote(proposalId, true)
      ).to.be.revertedWith("Governor: no voting power at snapshot");
    });

    it("attacker who delegates AFTER snapshot has zero power at snapshot", async function () {
      const { token, governor, owner, alice, attacker, treasury } = await deployFixture();

      // Attacker holds tokens but has NOT delegated before snapshot
      await token.connect(owner).mint(attacker.address, ethers.parseEther("500000"));
      // No delegate() call yet — undelegated balance = 0 voting power

      await mintAndDelegate(token, owner, alice, THRESHOLD);
      const { proposalId, snapshotBlock } = await createProposal(governor, alice, treasury);

      // Now attacker delegates (too late)
      await token.connect(attacker).delegate(attacker.address);

      const power = await governor.getVotingPowerAt(attacker.address, snapshotBlock);
      expect(power).to.equal(0n);

      await expect(
        governor.connect(attacker).vote(proposalId, true)
      ).to.be.revertedWith("Governor: no voting power at snapshot");
    });
  });

  // ── 5. Zero-balance voter ─────────────────────────────────────────────────

  describe("5. Zero-balance voter", function () {
    it("reverts when voter has zero balance at snapshot", async function () {
      const { token, governor, owner, alice, bob, treasury } = await deployFixture();

      await mintAndDelegate(token, owner, alice, THRESHOLD);
      const { proposalId } = await createProposal(governor, alice, treasury);

      // Bob has no tokens and no delegation
      await expect(
        governor.connect(bob).vote(proposalId, true)
      ).to.be.revertedWith("Governor: no voting power at snapshot");
    });
  });

  // ── 6. Multiple voters, quorum, execution ─────────────────────────────────

  describe("6. Multiple voters and execution", function () {
    it("tallies votes from multiple voters correctly", async function () {
      const { token, governor, owner, alice, bob, carol, treasury } =
        await deployFixture();

      const aliceAmt = ethers.parseEther("200");
      const bobAmt   = ethers.parseEther("150");
      const carolAmt = ethers.parseEther("50");

      await mintAndDelegate(token, owner, alice, aliceAmt);
      await mintAndDelegate(token, owner, bob,   bobAmt);
      await mintAndDelegate(token, owner, carol, carolAmt);

      const { proposalId } = await createProposal(governor, alice, treasury);

      await governor.connect(alice).vote(proposalId, true);
      await governor.connect(bob).vote(proposalId, true);
      await governor.connect(carol).vote(proposalId, false);

      const p = await governor.getProposal(proposalId);
      expect(p.forVotes).to.equal(aliceAmt + bobAmt);
      expect(p.againstVotes).to.equal(carolAmt);
    });

    it("executes a succeeded proposal and transfers funds", async function () {
      const { token, governor, owner, alice, bob, treasury } =
        await deployFixture();

      await mintAndDelegate(token, owner, alice, ethers.parseEther("200"));
      await mintAndDelegate(token, owner, bob,   ethers.parseEther("200"));

      const grantAmount = ethers.parseEther("1");
      const tx = await governor
        .connect(alice)
        .createProposal("Fund project X", grantAmount, treasury.address);
      const receipt = await tx.wait();
      const event   = receipt.logs
        .map((l) => { try { return governor.interface.parseLog(l); } catch { return null; } })
        .find((e) => e && e.name === "ProposalCreated");
      const proposalId = event.args.proposalId;

      await governor.connect(alice).vote(proposalId, true);
      await governor.connect(bob).vote(proposalId, true);

      // Advance past voting end
      await mine(Number(VOTING_PERIOD) + 1);

      const balanceBefore = await ethers.provider.getBalance(treasury.address);
      await governor.executeProposal(proposalId);
      const balanceAfter  = await ethers.provider.getBalance(treasury.address);

      expect(balanceAfter - balanceBefore).to.equal(grantAmount);

      const p = await governor.getProposal(proposalId);
      expect(p.executed).to.be.true;
    });
  });

  // ── 7. Double-vote prevention ─────────────────────────────────────────────

  describe("7. Double-vote prevention", function () {
    it("reverts when the same voter votes twice", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();

      await mintAndDelegate(token, owner, alice, ethers.parseEther("200"));
      const { proposalId } = await createProposal(governor, alice, treasury);

      await governor.connect(alice).vote(proposalId, true);

      await expect(
        governor.connect(alice).vote(proposalId, true)
      ).to.be.revertedWith("Governor: already voted");
    });
  });

  // ── 8. Cancelled proposal ─────────────────────────────────────────────────

  describe("8. Cancelled proposal", function () {
    it("cannot vote on a cancelled proposal", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();

      await mintAndDelegate(token, owner, alice, ethers.parseEther("200"));
      const { proposalId } = await createProposal(governor, alice, treasury);

      await governor.connect(owner).cancelProposal(proposalId);

      await expect(
        governor.connect(alice).vote(proposalId, true)
      ).to.be.revertedWith("Governor: cancelled");
    });
  });

  // ── 9. Proposal threshold ─────────────────────────────────────────────────

  describe("9. Proposal threshold", function () {
    it("reverts when proposer is below threshold", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();

      // Alice has less than THRESHOLD
      const belowThreshold = THRESHOLD - 1n;
      await mintAndDelegate(token, owner, alice, belowThreshold);

      await expect(
        governor
          .connect(alice)
          .createProposal("Sneaky proposal", ethers.parseEther("1"), treasury.address)
      ).to.be.revertedWith("Governor: proposer below threshold");
    });

    it("succeeds when proposer meets threshold exactly", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();

      await mintAndDelegate(token, owner, alice, THRESHOLD);

      await expect(
        governor
          .connect(alice)
          .createProposal("Exact threshold", ethers.parseEther("1"), treasury.address)
      ).to.not.be.reverted;
    });
  });

  // ── 10. Undelegated balance = zero voting power ───────────────────────────

  describe("10. Undelegated balance", function () {
    it("holder who never delegated has zero voting power", async function () {
      const { token, governor, owner, alice, bob, treasury } = await deployFixture();

      // Bob holds tokens but never calls delegate()
      await token.connect(owner).mint(bob.address, ethers.parseEther("500"));
      // No delegate() call

      await mintAndDelegate(token, owner, alice, THRESHOLD);
      const { proposalId, snapshotBlock } = await createProposal(governor, alice, treasury);

      const power = await governor.getVotingPowerAt(bob.address, snapshotBlock);
      expect(power).to.equal(0n);

      await expect(
        governor.connect(bob).vote(proposalId, true)
      ).to.be.revertedWith("Governor: no voting power at snapshot");
    });
  });

  // ── 11. getVotingPowerAt helper ───────────────────────────────────────────

  describe("11. getVotingPowerAt helper", function () {
    it("returns correct power for past block", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();

      const amount = ethers.parseEther("777");
      await mintAndDelegate(token, owner, alice, amount);

      const snap = await ethers.provider.getBlockNumber();
      await mine(5); // advance so snap is in the past

      const power = await governor.getVotingPowerAt(alice.address, snap);
      expect(power).to.equal(amount);
    });

    it("returns 0 for an account with no history at that block", async function () {
      const { token, governor, owner, alice, bob, treasury } = await deployFixture();

      await mintAndDelegate(token, owner, alice, THRESHOLD);
      const { snapshotBlock } = await createProposal(governor, alice, treasury);

      const power = await governor.getVotingPowerAt(bob.address, snapshotBlock);
      expect(power).to.equal(0n);
    });
  });

  // ── 12. Proposal state transitions ───────────────────────────────────────

  describe("12. Proposal state transitions", function () {
    it("Active → Succeeded → Executed", async function () {
      const { token, governor, owner, alice, bob, treasury } = await deployFixture();

      await mintAndDelegate(token, owner, alice, ethers.parseEther("200"));
      await mintAndDelegate(token, owner, bob,   ethers.parseEther("200"));

      const { proposalId } = await createProposal(governor, alice, treasury);

      expect(await governor.getProposalState(proposalId)).to.equal(0); // Active

      await governor.connect(alice).vote(proposalId, true);
      await governor.connect(bob).vote(proposalId, true);

      await mine(Number(VOTING_PERIOD) + 1);
      expect(await governor.getProposalState(proposalId)).to.equal(1); // Succeeded

      await governor.executeProposal(proposalId);
      expect(await governor.getProposalState(proposalId)).to.equal(3); // Executed
    });

    it("Active → Defeated when quorum not reached", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();

      // Alice has exactly THRESHOLD — below QUORUM
      await mintAndDelegate(token, owner, alice, THRESHOLD);
      const { proposalId } = await createProposal(governor, alice, treasury);

      await governor.connect(alice).vote(proposalId, true);
      await mine(Number(VOTING_PERIOD) + 1);

      expect(await governor.getProposalState(proposalId)).to.equal(2); // Defeated
    });
  });
});
