  (block.number - 1) Snapshot block stored on the proposal struct
 *  3.  4 5 Transferring tokens away after snapshot does NOT reduce voting power
 *  6.  atack:erwth zero baance at napshotcannt
 *  7.  Flash-loan attack:latedelgaio haszeropwr atsnapsho8 9  — correct tally
 *  10. Full lifecycle: vote →→ute → fnds rasferred111213t (below / exac) 4Uneleated balance = zroing pow
*  15. getVotingPoerA elper — correct past block /o fr unknown
*  16. getVotingPower(account, proposalI) hper
 *  17. Stat trnsis: Active→ Succeeded → Executed
 *  18. State trnsition:Active → Defeatd (quoum nt reached)
 * 19. voterPower maping records weight used
 *  20. Cannot vote outside voting wind (before start / aft end)      See with 10 ETH   →→1{proposald,B }
  
 
 
 ,
  grantAmount = ethers.parseEther("1"
)     gnAmount & 2───────────────-2→mut eqa334mt───────────4hubnsSnapsh``  });
  // ── 5. Post-snapshot transfer does NOT reducevoting power────────────────

descrbe("5. Pos-snapshot balance decrease", function () {
    itverythig
6 & 7preventon6-7Confirm apwrexpe(
     Aexpe(
     889— cr tally──9FOR and AGAINST 
  });

  // ── 10. Full lifecycle: vote → execute → funds transferred ────────────────
  describe("10. Full lifecycle", function () { grant     111112121313HRESHOLD - 1n44expe(
     55a 

    expect(
        wit goveror.getVotingPowerAt(ali.addres,)
     ).to.equal(amount);
    });

    t("return0 for an account wth ohisory at tat block", async function () {
      const { tokn,governor, owner, lice, bob, treaury } = awai deployFixture();await mintAndDelegate(token, owner, alie, THRESHOLD);
      c{ snashtBlock } = aait cratePoposal(governor,alice,tresury);

      expect(
        abob.ddress, snapshotBock)
      ).to.equal(0n);
    });
  });

  // ── 16. getVotngPower(acount, proposalId) hlper ────────────────────────

  describe("16 getVotingPower(ccount, proposalI) helper", function () {
    it("returns snapshot power for a given proposal", async function () {
      const { token, governor, owner, alice, treasury } = await eployFixtue();

      const amount = ethr.pareEther("400");
      await mintAndDelegate(token, owner, alice amount);

      const { proposalId } = awaitcreatePropoal(goveror, alice, tresury

        await governor.getVotingPer(alice.addrss, poposalId)
      pweproposlsnapshtpropoIdexpe(
     propoalId)
      ).to.equal(0);
    });

    it("reverts for n unknown proosalId", async function () {
      cont { governr, alice } = awai depyFixture(
 await
        governor.getVotingPer(alic.addess, 999n)
      .berevertedWith("Govrnor: nknown propos" 17 &817-8

    it("Active → Cancelled", async function () {      const { token, governor, owner, alice,treasury = await deployFixture(

      await mintAndDelegate(token, owner, alice, THRESHOLD);
      const { proposalId } = await createProposal(governor, alice, treasury);

      await governor.connect(owner).cancelProposal(proposalId);
      expect(await governor.getProposalState(proposalId)).to.equal(4); // Cancelled
    });
  });

  // ── 19. voterPower mapping ────────────────────────────────────────────────

  describe("19. voterPower mapping", function () {
    it("records the exact weight used when casting a vote", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();

      const amount = ethers.parseEther("250");
      await mintAndDelegate(token, owner, alice, amount);

      const { proposalId } = await createProposal(governor, alice, treasury);
      await governor.connect(alice).vote(proposalId, true);

      expect(
        await governor.voterPower(proposalId, alice.address)
      ).to.equal(amount);
    });
  });

  // ── 20. Voting window enforcement ────────────────────────────────────────

  describe("20. Voting window enforcement", function () {
    it("reverts when voting after the voting window has closed", async function () {
      const { token, governor, owner, alice, treasury } = await deployFixture();

      await mintAndDelegate(token, owner, alice, ethers.parseEther("200"));
      const { proposalId } = await createProposal(governor, alice, treasury);

      // Advance past the voting end
      await mine(Number(VOTING_PERIOD) + 2);

      await expect(
        governor.connect(alice).vote(proposalId, true)
      ).to.be.revertedWith("Governor: not in voting window");
    });
  });
