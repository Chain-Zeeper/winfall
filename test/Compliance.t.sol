// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import {FeedConfig} from "../src/interface/IPriceOracle.sol";
import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Pool} from "../src/Pool.sol";
import {IPool} from "../src/interface/IPool.sol";
import {PoolManager} from "../src/PoolManager.sol";
import {ClaimWindows} from "../src/libraries/ClaimWindows.sol";
import {Winfall} from "../src/interface/IPoolManager.sol";
import {Compliance} from "../src/Compliance.sol";
import {ICompliance} from "../src/interface/ICompliance.sol";
import {MockCoordSub} from "./Manager.t.sol";

contract ComplianceTest is Test {
    MockCoordSub coord;
    PoolManager mgr;
    Compliance kyc;

    address kycBackend = address(0xC1C);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);

    function setUp() public {
        coord = new MockCoordSub();
        mgr = new PoolManager(
            address(this), address(0x7EA), address(new Pool(address(coord), bytes32(0), 5)), address(coord), 5
        );
        kyc = new Compliance(address(this));
        kyc.grantRole(kyc.KYC_ROLE(), kycBackend);
        mgr.setCompliance(address(kyc));
    }

    // ---- helpers ----

    function _kyc(address wallet, ICompliance.Status status) internal {
        vm.prank(kycBackend);
        kyc.setStatus(wallet, status);
    }

    function _approve(address wallet) internal {
        _kyc(wallet, ICompliance.Status.Approved);
    }

    function _decline(address wallet) internal {
        _kyc(wallet, ICompliance.Status.Declined);
    }

    function _w() internal view returns (Winfall memory w) {
        uint256[] memory shares = new uint256[](2);
        (shares[0], shares[1]) = (7_000, 3_000);
        w.name = "W";
        w.ticketPrice = 1 ether;
        w.closeTime = block.timestamp + 1 days;
        w.winningShares = shares;
    }

    /// alice and bob hold one ticket each, both win, the pot is 10 ether (prizes 7 and 3)
    function _drawnPool() internal returns (address p) {
        p = mgr.createPool("W", _w(), new FeedConfig[](0));
        vm.startPrank(address(mgr));
        IPool(p).safeMint(alice, 1);
        IPool(p).safeMint(bob, 2);
        vm.stopPrank();
        vm.deal(p, 10 ether);
        vm.warp(block.timestamp + 1 days);
        coord.fulfill(p, mgr.requestWinners(p), 42);
        IPool(p).pickWinners();
    }

    function _indexOf(address p, address holder) internal view returns (uint256) {
        for (uint256 i; i < 2; i++) {
            if (IPool(p).winnerAt(i) == holder) return i;
        }
        revert("not a winner");
    }

    // ---- Compliance ----

    function _status(address wallet) internal view returns (ICompliance.Status s) {
        (s,) = kyc.statusOf(wallet);
    }

    function test_kycBackendSetsTheStatus() public {
        assertEq(uint8(_status(alice)), uint8(ICompliance.Status.None));
        assertFalse(kyc.isCompliant(alice));

        _approve(alice);
        assertTrue(kyc.isCompliant(alice));

        vm.warp(block.timestamp + 1 hours);
        _decline(alice); // a newer result replaces the older one
        (ICompliance.Status s, uint64 since) = kyc.statusOf(alice);
        assertEq(uint8(s), uint8(ICompliance.Status.Declined));
        assertEq(since, block.timestamp);
        assertFalse(kyc.isCompliant(alice));

        _kyc(alice, ICompliance.Status.None); // overturned
        (s, since) = kyc.statusOf(alice);
        assertEq(uint8(s), uint8(ICompliance.Status.None));
        assertEq(since, 0);
    }

    function test_approvalNeverExpires() public {
        _approve(alice);
        vm.warp(block.timestamp + 10 * 365 days);
        assertTrue(kyc.isCompliant(alice));
    }

    function test_zeroAdminRejected() public {
        vm.expectRevert(Compliance.ZERO_ADMIN.selector);
        new Compliance(address(0));
    }

    function test_batch() public {
        address[] memory wallets = new address[](2);
        (wallets[0], wallets[1]) = (alice, bob);
        vm.prank(kycBackend);
        kyc.setStatuses(wallets, ICompliance.Status.Approved);
        assertTrue(kyc.isCompliant(alice));
        assertTrue(kyc.isCompliant(bob));
    }

    function test_onlyTheKycBackend() public {
        bytes32 role = kyc.KYC_ROLE();
        vm.prank(address(0xBAD));
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(0xBAD), role)
        );
        kyc.setStatus(alice, ICompliance.Status.Approved);

        // the admin can take the role away
        kyc.revokeRole(role, kycBackend);
        vm.prank(kycBackend);
        vm.expectRevert();
        kyc.setStatus(alice, ICompliance.Status.Approved);
    }

    // ---- claiming ----

    function test_onlyCompliantWinnersCanClaim() public {
        address p = _drawnPool();
        assertEq(IPool(p).compliance(), address(kyc));
        uint256 i = _indexOf(p, alice);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IPool.NOT_COMPLIANT.selector, alice));
        IPool(p).claim(i);

        _decline(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IPool.NOT_COMPLIANT.selector, alice));
        IPool(p).claim(i);

        _approve(alice);
        vm.prank(alice);
        uint256 got = IPool(p).claim(i);
        assertEq(alice.balance, got);
    }

    function test_distributeSkipsHoldersThatArentCompliant() public {
        address p = _drawnPool();
        _approve(bob);
        assertEq(IPool(p).distribute(10), 1);
        assertEq(alice.balance, 0);
        assertGt(bob.balance, 0);
        assertFalse(IPool(p).prizeClaimed(_indexOf(p, alice)));
    }

    function test_poolsWithoutComplianceStayOpen() public {
        mgr.setCompliance(address(0));
        address p = _drawnPool();
        assertEq(IPool(p).distribute(10), 2);
        assertFalse(IPool(p).forfeitable(0));
    }

    // ---- forfeiting ----

    function _tiers() internal pure returns (IPool.ClaimWindow[] memory t) {
        t = new IPool.ClaimWindow[](2);
        t[0] = IPool.ClaimWindow({minPrize: 0, window: 7 days});
        t[1] = IPool.ClaimWindow({minPrize: 5 ether, window: 30 days});
    }

    function test_claimWindowGrowsWithThePrize() public {
        mgr.setClaimWindows(address(0), _tiers());
        address p = _drawnPool();
        uint256 big = IPool(p).prizeOf(0) == 7 ether ? 0 : 1;
        uint256 small = 1 - big;
        uint256 drawnAt = IPool(p).drawnAt();
        assertEq(IPool(p).claimDeadline(small), drawnAt + 7 days);
        assertEq(IPool(p).claimDeadline(big), drawnAt + 30 days);

        vm.warp(drawnAt + 7 days - 1);
        assertFalse(IPool(p).forfeitable(small));
        vm.expectRevert(abi.encodeWithSelector(IPool.CLAIM_WINDOW_OPEN.selector, drawnAt + 7 days));
        mgr.forfeit(p, small);

        vm.warp(drawnAt + 7 days);
        assertTrue(IPool(p).forfeitable(small));
        assertFalse(IPool(p).forfeitable(big));
        assertEq(mgr.forfeit(p, small), 3 ether);
        assertEq(IPool(p).winnerAt(small), address(0));
        assertTrue(IPool(p).winnersInfo()[small].forfeited);
        assertEq(IPool(p).rolloverAmount(), 3 ether);

        // the forfeited prize can only move into another pool
        address next = mgr.createPool("N", _w(), new FeedConfig[](0));
        assertEq(mgr.rollover(p, next), 3 ether);
        assertEq(next.balance, 3 ether);

        // the holder can't claim it anymore, even once verified
        address holder = IPool(p).getWinners()[small] == 1 ? alice : bob;
        _approve(holder);
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(IPool.ALREADY_CLAIMED.selector, small));
        IPool(p).claim(small);

        // the big prize later, rolled over by a second rollover
        vm.warp(drawnAt + 30 days);
        assertEq(mgr.forfeit(p, big), 7 ether);
        next = mgr.createPool("N2", _w(), new FeedConfig[](0)); // the first one closed by now
        assertEq(mgr.rollover(p, next), 7 ether);
        assertTrue(IPool(p).allClaimed());
        assertEq(p.balance, 0);
    }

    function test_compliantHoldersNeverLoseTheirPrize() public {
        address p = _drawnPool();
        _approve(alice);
        uint256 i = _indexOf(p, alice);
        vm.warp(block.timestamp + 365 days);
        assertFalse(IPool(p).forfeitable(i));
        vm.prank(address(mgr));
        vm.expectRevert(abi.encodeWithSelector(IPool.HOLDER_COMPLIANT.selector, alice));
        IPool(p).forfeit(i);
        vm.prank(alice);
        IPool(p).claim(i); // late, still paid
    }

    function test_declinedWinnerKeepsTheClaimWindow() public {
        address p = _drawnPool(); // default window 30 days
        uint256 i = _indexOf(p, alice);
        uint256 drawnAt = IPool(p).drawnAt();

        vm.warp(drawnAt + 1 days);
        _decline(alice);
        assertFalse(IPool(p).forfeitable(i)); // declined, but the window is still open
        vm.expectRevert(abi.encodeWithSelector(IPool.CLAIM_WINDOW_OPEN.selector, drawnAt + 30 days));
        mgr.forfeit(p, i);

        vm.warp(drawnAt + 30 days - 1);
        assertFalse(IPool(p).forfeitable(i));
        vm.warp(drawnAt + 30 days);
        assertTrue(IPool(p).forfeitable(i));
        uint256 prize = IPool(p).prizeOf(i);
        assertEq(mgr.forfeit(p, i), prize);
        assertEq(IPool(p).rolloverAmount(), prize);
    }

    function test_declinedWinnerApprovedOnAppealCollects() public {
        address p = _drawnPool();
        uint256 i = _indexOf(p, alice);
        _decline(alice);
        vm.warp(IPool(p).drawnAt() + 20 days);
        _approve(alice); // overturned inside the window
        vm.prank(alice);
        IPool(p).claim(i);
        assertGt(alice.balance, 0);
    }

    function test_rulesAreFixedWhenThePoolIsCreated() public {
        address p = mgr.createPool("W", _w(), new FeedConfig[](0));
        mgr.setClaimWindows(address(0), _tiers());
        assertEq(IPool(p).claimWindowOf(100 ether), 30 days); // the default when it was created
    }

    function test_claimWindowValidation() public {
        IPool.ClaimWindow[] memory t = _tiers();
        t[0].minPrize = 1;
        vm.expectRevert(ClaimWindows.INVALID_CLAIM_WINDOWS.selector);
        mgr.setClaimWindows(address(0), t);
        t = _tiers();
        t[1].window = 1 hours;
        vm.expectRevert(ClaimWindows.INVALID_CLAIM_WINDOWS.selector);
        mgr.setClaimWindows(address(0), t);
        t = _tiers();
        t[1].window = 365 days + 1; // longer than a year
        vm.expectRevert(ClaimWindows.INVALID_CLAIM_WINDOWS.selector);
        mgr.setClaimWindows(address(0), t);
        t[1].window = 365 days; // a year is the limit
        mgr.setClaimWindows(address(0), t);
        vm.expectRevert(ClaimWindows.INVALID_CLAIM_WINDOWS.selector);
        mgr.setDefaultClaimWindow(366 days);
        t = _tiers();
        t[1].minPrize = 0;
        vm.expectRevert(ClaimWindows.INVALID_CLAIM_WINDOWS.selector);
        mgr.setClaimWindows(address(0), t);
        vm.prank(alice);
        vm.expectRevert();
        mgr.setCompliance(address(0));
    }

    // ---- selling a winning ticket ----

    address buyer = address(0xB1E5);

    function _sell(address p, address from, address to) internal {
        vm.prank(from);
        Pool(payable(p)).transferFrom(from, to, 1); // alice holds ticket 1
    }

    function test_verifiedBuyerCollectsASoldWinningTicket() public {
        address p = _drawnPool();
        uint256 i = _indexOf(p, alice);
        _decline(alice); // the seller couldn't pass kyc
        _sell(p, alice, buyer);
        assertEq(IPool(p).winnerAt(i), buyer);

        _approve(buyer);
        uint256 prize = IPool(p).prizeOf(i);
        vm.prank(buyer);
        IPool(p).claim(i);
        assertEq(buyer.balance, prize);
        assertEq(alice.balance, 0);
        assertEq(IPool(p).winnerAt(i), buyer); // paid to
    }

    function test_sellerCantClaimAfterSelling() public {
        address p = _drawnPool();
        uint256 i = _indexOf(p, alice);
        _approve(alice);
        _sell(p, alice, buyer);
        vm.prank(alice);
        vm.expectRevert(IPool.NOT_TICKET_OWNER.selector);
        IPool(p).claim(i);
    }

    function test_sellingDoesntResetTheClaimDeadline() public {
        address p = _drawnPool(); // default window 30 days
        uint256 i = _indexOf(p, alice);
        uint256 deadline = IPool(p).claimDeadline(i);
        assertEq(deadline, IPool(p).drawnAt() + 30 days);

        vm.warp(deadline - 1 days);
        _sell(p, alice, buyer); // bought a day before the deadline, buyer has no kyc yet
        assertEq(IPool(p).claimDeadline(i), deadline);
        assertFalse(IPool(p).forfeitable(i));

        vm.warp(deadline);
        assertTrue(IPool(p).forfeitable(i)); // the buyer ran out of time
        mgr.forfeit(p, i);
        _approve(buyer);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(IPool.ALREADY_CLAIMED.selector, i));
        IPool(p).claim(i);
    }

    function test_soldToAVerifiedBuyerItCantBeForfeited() public {
        address p = _drawnPool();
        uint256 i = _indexOf(p, alice);
        _decline(alice);
        _approve(buyer);
        vm.warp(IPool(p).drawnAt() + 365 days);
        assertTrue(IPool(p).forfeitable(i)); // declined seller, long past the deadline
        _sell(p, alice, buyer);
        assertFalse(IPool(p).forfeitable(i)); // the verified buyer keeps it however late
        vm.prank(buyer);
        IPool(p).claim(i);
    }

    function test_sellingDoesntChangeTheDeadlineForADeclinedSeller() public {
        address p = _drawnPool();
        uint256 i = _indexOf(p, alice);
        uint256 drawnAt = IPool(p).drawnAt();
        _decline(alice);

        _sell(p, alice, buyer); // a wallet without any kyc result
        vm.warp(drawnAt + 30 days - 1);
        assertFalse(IPool(p).forfeitable(i));
        vm.warp(drawnAt + 30 days);
        assertTrue(IPool(p).forfeitable(i)); // the deadline is the same for everyone
    }

    function test_buyerDeclinedAfterBuying() public {
        address p = _drawnPool();
        uint256 i = _indexOf(p, alice);
        vm.warp(IPool(p).drawnAt() + 10 days);
        _sell(p, alice, buyer);
        _decline(buyer); // declined on day 10
        assertFalse(IPool(p).forfeitable(i)); // still the 30 day deadline
        vm.warp(IPool(p).drawnAt() + 30 days);
        assertTrue(IPool(p).forfeitable(i));
    }

    // ---- renouncing ----

    function test_winnerRenouncesAndItRollsOverRightAway() public {
        address p = _drawnPool();
        uint256 i = _indexOf(p, alice);
        uint256 prize = IPool(p).prizeOf(i);
        address next = mgr.createPool("N", _w(), new FeedConfig[](0));

        vm.prank(alice); // never did kyc, and doesn't want to
        assertEq(IPool(p).renounce(i), prize);
        assertTrue(Pool(payable(p)).prizeForfeited(i));
        assertEq(IPool(p).winnerAt(i), address(0));

        // no claim deadline to wait for
        assertEq(mgr.rollover(p, next), prize);
        assertEq(next.balance, prize);

        // can't be undone
        _approve(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IPool.ALREADY_CLAIMED.selector, i));
        IPool(p).claim(i);
    }

    function test_onlyTheHolderCanRenounce() public {
        address p = _drawnPool();
        uint256 i = _indexOf(p, alice);
        vm.prank(bob);
        vm.expectRevert(IPool.NOT_TICKET_OWNER.selector);
        IPool(p).renounce(i);
        vm.prank(address(mgr)); // not even the manager
        vm.expectRevert(IPool.NOT_TICKET_OWNER.selector);
        IPool(p).renounce(i);
    }

    function test_cantRenounceAPaidPrize() public {
        address p = _drawnPool();
        uint256 i = _indexOf(p, alice);
        _approve(alice);
        vm.startPrank(alice);
        IPool(p).claim(i);
        vm.expectRevert(abi.encodeWithSelector(IPool.ALREADY_CLAIMED.selector, i));
        IPool(p).renounce(i);
        vm.stopPrank();
    }

    function test_renouncedAndForfeitedRollOverTogether() public {
        mgr.setClaimWindows(address(0), _tiers()); // 3 ether prize: 7 days, 7 ether: 30 days
        address p = _drawnPool();
        uint256 big = IPool(p).prizeOf(0) == 7 ether ? 0 : 1;
        uint256 small = 1 - big;

        vm.prank(IPool(p).winnerAt(big));
        IPool(p).renounce(big);
        vm.warp(IPool(p).drawnAt() + 7 days);
        mgr.forfeit(p, small);
        address next = mgr.createPool("N", _w(), new FeedConfig[](0));
        assertEq(mgr.rollover(p, next), 10 ether);
        assertTrue(IPool(p).allClaimed());
    }

    // ---- the pool enforces the deadline itself ----

    function test_poolRefusesAnEarlyForfeitEvenFromItsOwner() public {
        address p = _drawnPool();
        uint256 i = _indexOf(p, alice); // never did kyc
        uint256 deadline = IPool(p).drawnAt() + 30 days;
        vm.warp(deadline - 1);
        vm.prank(address(mgr)); // straight to the pool, past any manager check
        vm.expectRevert(abi.encodeWithSelector(IPool.CLAIM_WINDOW_OPEN.selector, deadline));
        IPool(p).forfeit(i);
        vm.warp(deadline);
        vm.prank(address(mgr));
        IPool(p).forfeit(i);
    }

    function test_claimWindowsCantChangeAfterCreation() public {
        address p = mgr.createPool("W", _w(), new FeedConfig[](0));
        IPool.ClaimWindow[] memory shorter = new IPool.ClaimWindow[](1);
        shorter[0] = IPool.ClaimWindow({minPrize: 0, window: 1 days});
        vm.prank(address(mgr));
        vm.expectRevert(IPool.CLAIM_WINDOWS_FIXED.selector);
        IPool(p).setClaimWindows(shorter);
        assertEq(IPool(p).claimWindows().length, 1);
        assertEq(IPool(p).claimWindows()[0].window, 30 days);
    }

    function test_poolValidatesItsClaimWindows() public {
        Pool p = Pool(payable(Clones.clone(mgr.poolImplementation())));
        p.initialize(
            address(this),
            "P",
            "P",
            IPool.PoolConfig(2, _shares(), new uint16[](0), address(0), block.timestamp + 1 days)
        );
        IPool.ClaimWindow[] memory t = new IPool.ClaimWindow[](1);
        t[0] = IPool.ClaimWindow({minPrize: 0, window: 366 days});
        vm.expectRevert(ClaimWindows.INVALID_CLAIM_WINDOWS.selector);
        p.setClaimWindows(t);
        vm.expectRevert(ClaimWindows.INVALID_CLAIM_WINDOWS.selector);
        p.setClaimWindows(new IPool.ClaimWindow[](0));
        vm.expectRevert(IPool.NO_CLAIM_WINDOWS.selector);
        p.claimWindowOf(1 ether);
    }

    function _shares() internal pure returns (uint256[] memory s) {
        s = new uint256[](2);
        (s[0], s[1]) = (7_000, 3_000);
    }

    /// distribute() goes past winners without kyc, distributeTo() pays them once they're approved
    function test_distributeToPaysWinnersApprovedLater() public {
        address p = _drawnPool();
        vm.prank(address(0xBAD)); // anyone, right after the draw
        assertEq(IPool(p).distribute(10), 0);
        _approve(alice);
        assertEq(IPool(p).distribute(10), 0); // it doesn't come back to them

        uint256[] memory indexes = new uint256[](3);
        (indexes[0], indexes[1], indexes[2]) = (0, 1, _indexOf(p, alice)); // bob isn't approved, alice is in twice
        uint256 prize = IPool(p).prizeOf(_indexOf(p, alice));
        assertEq(IPool(p).distributeTo(indexes), 1);
        assertEq(alice.balance, prize);
        assertEq(bob.balance, 0);

        _approve(bob);
        assertEq(IPool(p).distributeTo(indexes), 1);
        assertEq(alice.balance + bob.balance, 10 ether);
        assertTrue(IPool(p).allClaimed());
        assertEq(IPool(p).distributeTo(indexes), 0);
    }

    function test_distributeToNeedsTheDraw() public {
        address p = mgr.createPool("W", _w(), new FeedConfig[](0));
        vm.expectRevert(IPool.WINNERS_NOT_PICKED.selector);
        IPool(p).distributeTo(new uint256[](1));
    }
}
