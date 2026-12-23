// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;
import {FeedConfig} from "../src/interface/IPriceOracle.sol";
import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {VRFV2PlusClient} from "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";
import {Pool} from "../src/Pool.sol";
import {PoolManager, UNKNOWN_POOL, VRF_CONFIG_MISMATCH, VRF_BALANCE_TOO_LOW} from "../src/PoolManager.sol";
import {Winfall} from "../src/interface/IPoolManager.sol";
import {IPool} from "../src/interface/IPool.sol";

contract MockCoordSub {
    uint256 next = 1;
    mapping(address => bool) public consumer;

    function requestRandomWords(VRFV2PlusClient.RandomWordsRequest calldata r) external returns (uint256) {
        require(consumer[msg.sender], "not consumer");
        lastSubId = r.subId;
        pending[r.subId]++;
        subOfRequest[next] = r.subId;
        return next++;
    }

    function addConsumer(uint256, address c) external {
        consumer[c] = true;
    }

    // like the real coordinator: no consumer is removed while a request of the subscription is pending, nor from
    // within the callback
    error PendingRequestExists();
    error Reentrant();

    bool locked;
    mapping(uint256 => uint256) public pending;
    mapping(uint256 => uint256) subOfRequest;

    function pendingRequestExists(uint256 subId) public view returns (bool) {
        return pending[subId] > 0;
    }

    function removeConsumer(uint256 subId, address c) external {
        require(!locked, Reentrant());
        require(!pendingRequestExists(subId), PendingRequestExists());
        require(consumer[c], "not consumer");
        consumer[c] = false;
    }

    uint256 public lastSubId;
    uint256 subs = 1000;
    mapping(uint256 => uint96) public linkBalance;

    function createSubscription() external returns (uint256) {
        return ++subs;
    }

    function fund(uint256 subId, uint96 amount) external {
        linkBalance[subId] += amount;
    }

    function getSubscription(uint256 subId) external view returns (uint96, uint96, uint64, address, address[] memory) {
        return (linkBalance[subId], 0, 0, subOwner, new address[](0));
    }

    // two step subscription ownership, like the real coordinator
    address public subOwner;
    address public pendingSubOwner;

    function requestSubscriptionOwnerTransfer(uint256, address newOwner) external {
        pendingSubOwner = newOwner;
    }

    function acceptSubscriptionOwnerTransfer(uint256) external {
        require(msg.sender == pendingSubOwner, "not requested owner");
        subOwner = msg.sender;
        pendingSubOwner = address(0);
    }

    function fulfill(address p, uint256 id, uint256 word) external {
        uint256[] memory w = new uint256[](1);
        w[0] = word;
        if (subOfRequest[id] != 0) {
            pending[subOfRequest[id]]--;
            subOfRequest[id] = 0;
        }
        locked = true;
        Pool(payable(p)).rawFulfillRandomWords(id, w);
        locked = false;
    }
}

contract ManagerTest is Test {
    MockCoordSub coord;
    Pool impl;
    PoolManager mgr;

    function setUp() public {
        coord = new MockCoordSub();
        impl = new Pool(address(coord), bytes32(0), 5);
        mgr = new PoolManager(address(this), address(0x7EA), address(impl), address(coord), 5);
    }

    function _w(uint256 close) internal pure returns (Winfall memory w) {
        uint256[] memory shares = new uint256[](2);
        shares[0] = 7_000;
        shares[1] = 3_000;
        w.name = "Winfall #1";
        w.ticketPrice = 1 ether;
        w.closeTime = close;
        w.winningShares = shares;
    }

    function test_createPoolClones() public {
        address p = mgr.createPool("WF1", _w(block.timestamp + 2 days), new FeedConfig[](0));
        assertEq(Pool(payable(p)).owner(), address(mgr));
        assertEq(Pool(payable(p)).name(), "Winfall #1");
        assertEq(IPool(p).getConfig().totalWinners, 2);
        assertFalse(coord.consumer(p)); // only registered for its draw
        assertEq(mgr.winfalls(p).pool, p);
        assertEq(mgr.winfalls(p).winningShares[0], 7_000);
        assertEq(mgr.totalPools(), 1);
        assertLt(p.code.length, 100); // minimal proxy
    }

    function test_fullRoundThroughManager() public {
        address p = mgr.createPool("WF1", _w(block.timestamp + 2 days), new FeedConfig[](0));
        vm.prank(address(mgr));
        IPool(p).safeMint(address(0xA11CE), 1);
        vm.prank(address(mgr));
        IPool(p).safeMint(address(0xB0B), 2);
        vm.deal(p, 10 ether);
        vm.warp(block.timestamp + 2 days);
        uint256 r = mgr.requestWinners(p);
        coord.fulfill(p, r, 3);
        assertTrue(coord.consumer(p));
        IPool(p).pickWinners();
        assertFalse(coord.consumer(p)); // the slot is freed with the draw
        assertEq(IPool(p).distribute(10), 2);
        assertEq(address(0xA11CE).balance + address(0xB0B).balance, 10 ether);
        assertEq(p.balance, 0); // paid out
        assertEq(mgr.getPrizePool(p), 10 ether); // still reports the pot that was played for
    }

    function test_rejects() public {
        vm.expectRevert(IPool.INVALID_CLOSE_TIME.selector); // has to be in the future
        mgr.createPool("X", _w(block.timestamp), new FeedConfig[](0));
        // no minimum duration: a pool can be open for a few minutes
        address quick = mgr.createPool("X", _w(block.timestamp + 5 minutes), new FeedConfig[](0));
        assertTrue(IPool(quick).isOpen());
        vm.expectRevert(abi.encodeWithSelector(UNKNOWN_POOL.selector, address(0xBAD)));
        mgr.requestWinners(address(0xBAD));
        Pool other = new Pool(address(0xC0), bytes32(0), 5); // another coordinator
        vm.expectRevert(VRF_CONFIG_MISMATCH.selector);
        mgr.setPoolImplementation(address(other));
        vm.prank(address(0xE71));
        vm.expectRevert();
        mgr.createPool("X", _w(block.timestamp + 2 days), new FeedConfig[](0));
    }

    function test_rolesCreatorsCanRunPoolsButNotAdminActions() public {
        address alice = address(0xA11CE);
        address bob = address(0xB0B);
        bytes32 creator = mgr.POOL_CREATOR_ROLE();
        mgr.grantRole(creator, alice);
        mgr.grantRole(creator, bob);

        vm.prank(alice);
        address p1 = mgr.createPool("A", _w(block.timestamp + 2 days), new FeedConfig[](0));
        vm.prank(bob);
        address p2 = mgr.createPool("B", _w(block.timestamp + 2 days), new FeedConfig[](0));
        assertEq(mgr.totalPools(), 2);

        // bob can run alice's pool too, roles are manager wide
        vm.prank(address(mgr));
        IPool(p1).safeMint(address(0x1111), 1);
        vm.warp(block.timestamp + 2 days);
        vm.prank(bob);
        mgr.requestWinners(p1);

        // creators can't do admin actions
        vm.startPrank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, bytes32(0))
        );
        mgr.rescuePoolFunds(p2, address(0), alice, 1);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, bytes32(0))
        );
        mgr.setPoolImplementation(address(impl));
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, bytes32(0))
        );
        mgr.grantRole(creator, address(0xE71));
        vm.stopPrank();

        // revoke works
        mgr.revokeRole(creator, bob);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, bob, creator));
        mgr.createPool("C", _w(block.timestamp + 2 days), new FeedConfig[](0));
    }

    function test_vrfSubscriptionHandOver() public {
        // the deployer offers the subscription to the manager, the manager's admin accepts
        coord.requestSubscriptionOwnerTransfer(5, address(mgr));
        vm.prank(address(0xE71));
        vm.expectRevert(); // admin only
        mgr.acceptVrfSubscription();
        mgr.acceptVrfSubscription();
        assertEq(coord.subOwner(), address(mgr));

        // and the admin can offer it on, e.g. to a new manager
        vm.prank(address(0xE71));
        vm.expectRevert();
        mgr.transferVrfSubscription(5, address(0xE71));
        mgr.transferVrfSubscription(5, address(0x1234));
        assertEq(coord.pendingSubOwner(), address(0x1234));
    }

    /// a closed pool with one ticket, ready to be drawn
    function _closedPool() internal returns (address p) {
        p = mgr.createPool("WF1", _w(block.timestamp + 2 days), new FeedConfig[](0));
        vm.prank(address(mgr));
        IPool(p).safeMint(address(0xA11CE), 1);
        vm.warp(block.timestamp + 2 days);
    }

    /// an unanswered draw is retried on a new subscription, and the first answer still counts
    function test_newVrfSubscriptionTakesOverDraws() public {
        address p = _closedPool();
        uint256 first = mgr.requestWinners(p);
        assertEq(coord.lastSubId(), 5);

        vm.prank(address(0xE71));
        vm.expectRevert(); // admin only
        mgr.createVrfSubscription();
        uint256 subId = mgr.createVrfSubscription();
        assertEq(mgr.vrfSubscriptionId(), subId);

        vm.warp(block.timestamp + 10 minutes);
        uint256 retry = mgr.requestWinners(p); // the pool existed before the new subscription
        assertEq(coord.lastSubId(), subId);
        assertEq(Pool(payable(p)).vrfSubscriptionId(), subId);
        coord.fulfill(p, first, 3);
        coord.fulfill(p, retry, 4);
        assertEq(Pool(payable(p)).randomSeed(), 3);

        vm.expectRevert(); // only the manager picks a pool's subscription
        Pool(payable(p)).setVrfSubscription(7);
    }

    function test_noDrawWithoutEnoughLink() public {
        vm.prank(address(0xE71));
        vm.expectRevert(); // admin only
        mgr.setMinVrfBalance(1);
        mgr.setMinVrfBalance(2 ether);
        address p = _closedPool();
        coord.fund(5, 2 ether - 1);
        vm.expectRevert(abi.encodeWithSelector(VRF_BALANCE_TOO_LOW.selector, 2 ether - 1, 2 ether));
        mgr.requestWinners(p);
        assertFalse(coord.consumer(p));
        coord.fund(5, 1);
        mgr.requestWinners(p);
        assertTrue(coord.consumer(p));
    }

    /// no vrf request, so neither LINK nor a consumer slot is needed
    function test_poolWithoutTicketsNeedsNoLink() public {
        mgr.setMinVrfBalance(2 ether);
        address p = mgr.createPool("WF1", _w(block.timestamp + 2 days), new FeedConfig[](0));
        vm.warp(block.timestamp + 2 days);
        assertEq(mgr.requestWinners(p), 0);
        assertTrue(IPool(p).drawn());
        assertFalse(coord.consumer(p));
    }

    // ---- vrf consumer slots free themselves ----

    function _closedPools(uint256 n) internal returns (address[] memory p) {
        p = new address[](n);
        for (uint256 i; i < n; i++) {
            p[i] = mgr.createPool("WF1", _w(block.timestamp + 2 days), new FeedConfig[](0));
            vm.prank(address(mgr));
            IPool(p[i]).safeMint(address(0xA11CE), 1);
        }
        vm.warp(block.timestamp + 2 days);
    }

    /// another pool's pending request keeps the slot taken, the draw goes through and the slot is freed later
    function test_slotKeptByAPendingRequestIsFreedByTheNextDraw() public {
        address[] memory p = _closedPools(2);
        uint256 r0 = mgr.requestWinners(p[0]);
        uint256 r1 = mgr.requestWinners(p[1]);
        coord.fulfill(p[0], r0, 1);
        vm.prank(address(0xBEEF)); // anyone
        IPool(p[0]).pickWinners();
        assertTrue(IPool(p[0]).drawn());
        assertTrue(coord.consumer(p[0]));
        assertEq(mgr.vrfConsumers().length, 2);

        coord.fulfill(p[1], r1, 1);
        IPool(p[1]).pickWinners();
        assertFalse(coord.consumer(p[0]));
        assertFalse(coord.consumer(p[1]));
        assertEq(mgr.vrfConsumers().length, 0);
    }

    /// pools whose winners aren't picked yet keep their slot, and one call frees a limited number
    function test_releasesAreCappedAndSkipUndrawnPools() public {
        address[] memory p = _closedPools(9);
        uint256[] memory r = new uint256[](8);
        for (uint256 i; i < 8; i++) {
            r[i] = mgr.requestWinners(p[i]);
        }
        for (uint256 i; i < 7; i++) {
            coord.fulfill(p[i], r[i], 1);
            IPool(p[i]).pickWinners(); // p[7] is still pending
        }
        assertEq(mgr.vrfConsumers().length, 8);
        coord.fulfill(p[7], r[7], 1); // answered, not picked

        mgr.requestWinners(p[8]); // frees 5, then takes one
        assertEq(mgr.vrfConsumers().length, 4);
        assertTrue(coord.consumer(p[7]));
        assertTrue(coord.consumer(p[8]));
    }

    /// slots on a replaced subscription don't get in the way of the new one
    function test_replacedSubscriptionIsForgotten() public {
        address[] memory p = _closedPools(3);
        uint256 r0 = mgr.requestWinners(p[0]);
        mgr.requestWinners(p[1]); // never answered
        coord.fulfill(p[0], r0, 1);
        IPool(p[0]).pickWinners();
        mgr.createVrfSubscription();
        uint256 r2 = mgr.requestWinners(p[2]);
        assertEq(mgr.vrfConsumers().length, 1);
        coord.fulfill(p[2], r2, 1);
        IPool(p[2]).pickWinners();
        assertEq(mgr.vrfConsumers().length, 0);
        assertFalse(coord.consumer(p[2]));
    }

    function test_onlyPoolsReportADraw() public {
        vm.expectRevert(abi.encodeWithSelector(UNKNOWN_POOL.selector, address(this)));
        mgr.onPoolDrawn();
    }

    /// whatever goes wrong with the release, the winners stay picked
    function test_failedReleaseDoesntUndoTheDraw() public {
        address p = _closedPool();
        coord.fulfill(p, mgr.requestWinners(p), 1);
        vm.mockCallRevert(address(coord), abi.encodeWithSelector(coord.pendingRequestExists.selector), "down");
        assertEq(IPool(p).pickWinners().length, 1);
        vm.clearMockedCalls();
        assertTrue(coord.consumer(p));
        mgr.releaseVrfConsumer(p); // by hand
        assertFalse(coord.consumer(p));
        assertEq(mgr.vrfConsumers().length, 0);
    }

    /// too little gas to free the slot reverts the draw instead of leaving the slot taken without a sign of it
    function test_lowGasCantSkipTheRelease() public {
        address p = _closedPool();
        coord.fulfill(p, mgr.requestWinners(p), 1);
        for (uint256 gas = 200_000; gas <= 3_000_000; gas += 200_000) {
            vm.expectRevert();
            IPool(p).pickWinners{gas: gas}();
        }
        IPool(p).pickWinners{gas: 3_500_000}();
        assertFalse(coord.consumer(p));
    }
}
