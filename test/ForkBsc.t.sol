// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;
import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPancakeV3Factory} from "@pancakeswap/v3-core/contracts/interfaces/IPancakeV3Factory.sol";
import {IPancakeV3Pool} from "@pancakeswap/v3-core/contracts/interfaces/IPancakeV3Pool.sol";
import {Pool} from "../src/Pool.sol";
import "../src/PoolManager.sol";
import {PancakeV3Swapper} from "../src/PancakeV3Swapper.sol";
import {ChainlinkPriceOracle} from "../src/ChainlinkPriceOracle.sol";
import {Winfall, Payment} from "../src/interface/IPoolManager.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {MockCoordSub} from "./Manager.t.sol";
import {CreatePool} from "../script/CreatePool.s.sol";

/// runs against a fork of bnb chain mainnet with the real pancakeswap v3 contracts and pools and the real chainlink
/// price feeds. vrf is still mocked, the draw isn't what's tested here
contract ForkBscTest is Test {
    // verified on chain: symbol/decimals of the tokens, SmartRouter.factory() == FACTORY, SmartRouter.WETH9() == WBNB
    address constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant BTCB = 0x7130d2A12B9BCbFAe4f2634d864A1Ee1Ce3Ead9c;
    address constant ETH = 0x2170Ed0880ac9A755fd29B2688956BD959F933F8;
    address constant FACTORY = 0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865;
    address constant SMART_ROUTER = 0x13f4EA83D0bd40E75C8222255bc855a974568Dd4;
    // chainlink usd feeds, verified on chain: description() and 8 decimals
    address constant USDT_USD = 0xB97Ad0E74fa7d920791E90258A6E2085088b4320;
    address constant BTC_USD = 0x264990fbd0A4796A3E3d8E37C4d5F87a3aCa5Ebf;
    address constant ETH_USD = 0x9ef1B8c0E4F7dc8bF5719Ea496883DC6401d5b2e;
    address constant BNB_USD = 0x0567F2323251f0Aab15c8dFb1967E4e8A7D42aeE;
    uint160 constant MIN_SQRT_RATIO = 4295128739;

    PoolManager mgr;
    PancakeV3Swapper swapper;
    ChainlinkPriceOracle oracle;
    address treasury = makeAddr("treasury");
    address ref = makeAddr("ref");
    address buyer = makeAddr("buyer");

    function setUp() public {
        string memory rpc = vm.envOr("BSC_RPC_URL", string("https://bsc-dataseed.bnbchain.org"));
        uint256 forkBlock = vm.envOr("BSC_FORK_BLOCK", uint256(0)); // pin a block for reproducible runs
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);
        swapper = new PancakeV3Swapper(SMART_ROUTER, WBNB);
        // max age 1 hour: the hijack test leaves 30 minutes for the old twap window
        oracle = new ChainlinkPriceOracle(address(this));
        oracle.setFeed(USDT, USDT_USD, 1 hours);
        oracle.setFeed(BTCB, BTC_USD, 1 hours);
        oracle.setFeed(ETH, ETH_USD, 1 hours);
        oracle.setFeed(WBNB, BNB_USD, 1 hours);
        MockCoordSub coord = new MockCoordSub();
        mgr = new PoolManager(
            address(this), treasury, address(new Pool(address(coord), bytes32(0), 5)), address(coord), 5
        );
        mgr.setSwapper(address(swapper));
        mgr.setPriceOracle(address(oracle));
    }

    function _pool(address pay, address pot, uint256 ticketPrice) internal returns (address) {
        uint256[] memory shares = new uint256[](1);
        shares[0] = 10_000;
        Winfall memory w;
        w.name = "fork";
        w.ticketPrice = ticketPrice;
        w.paymentToken = pay;
        w.currency = pot;
        w.feeBps = 500;
        w.referralBps = 100;
        w.closeTime = block.timestamp + 2 days;
        w.winningShares = shares;
        return mgr.createPool("F", w, new FeedConfig[](0));
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory r) {
        r = new uint256[](2);
        r[0] = a;
        r[1] = b;
    }

    function _path(address a, uint24 fee, address b) internal pure returns (bytes memory) {
        return abi.encodePacked(a, fee, b);
    }

    function _pay(address tokenIn, uint256 maxAmountIn, bytes memory potPath, bytes memory feePath)
        internal
        view
        returns (Payment memory)
    {
        return Payment(tokenIn, maxAmountIn, block.timestamp + 60, potPath, feePath);
    }

    /// token1 per token0 of a pancake pool right now, both tokens with 18 decimals, scaled by 1e18
    function _spot(address pancakePool) internal view returns (uint256) {
        (uint160 sqrtP,,,,,,) = IPancakeV3Pool(pancakePool).slot0();
        return Math.mulDiv(uint256(sqrtP) * sqrtP, 1e18, 1 << 192);
    }

    /// chainlink's price agrees with the deepest pancake pool, the market it's checked against
    function test_fork_oraclePrices() public view {
        uint256 btcInUsdt = oracle.convert(BTCB, USDT, 1e18);
        console.log("1 BTCB in USDT, chainlink   ", btcInUsdt / 1e18);
        // usdt is token0 of the 0.05% pool, so its price is btcb per usdt
        uint256 market = 1e36 / _spot(IPancakeV3Factory(FACTORY).getPool(USDT, BTCB, 500));
        console.log("1 BTCB in USDT, pancake 0.05%", market / 1e18);
        assertApproxEqRel(btcInUsdt, market, 0.01e18);
        assertApproxEqRel(oracle.convert(USDT, BTCB, btcInUsdt), 1e18, 1e9); // round trip, rounding aside
    }

    function test_fork_buyUsdtIntoBtcbPot() public {
        address p = _pool(USDT, BTCB, 100e18);
        deal(USDT, buyer, 1_000e18);
        // the pot is owed the btcb that 190 usdt are worth at chainlink, the buyer pays what that costs on the market
        uint256 owed = oracle.convert(USDT, BTCB, 190e18);
        vm.startPrank(buyer);
        IERC20(USDT).approve(address(mgr), type(uint256).max);
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(USDT, 250e18, _path(USDT, 500, BTCB), ""), ref);
        vm.stopPrank();

        uint256 spent = 1_000e18 - IERC20(USDT).balanceOf(buyer);
        console.log("BTCB owed to the pot (190 USDT at chainlink)", owed);
        console.log("USDT the buyer paid for 2 tickets of 100", spent);
        assertEq(IERC20(BTCB).balanceOf(p), owed);
        assertApproxEqRel(spent, 200e18, 0.02e18); // fee + the btcb at market, within 2% of the nominal price
        assertEq(IERC20(USDT).balanceOf(treasury), 8e18);
        assertEq(mgr.referralEarnings(ref, USDT), 2e18);
        assertEq(IERC20(USDT).balanceOf(address(mgr)), 2e18);
        assertEq(IERC20(USDT).balanceOf(address(swapper)), 0);
        assertEq(Pool(payable(p)).ownerOf(2), buyer);
    }

    function test_fork_buyWithNativeBnbIntoBtcbPot() public {
        address p = _pool(USDT, BTCB, 100e18);
        vm.deal(buyer, 10 ether);
        vm.prank(buyer);
        mgr.buyTicketsWith{value: 1 ether}(
            p, _ids(1, 2), _pay(address(0), 1 ether, _path(WBNB, 500, BTCB), _path(WBNB, 500, USDT)), ref
        );

        uint256 spent = 10 ether - buyer.balance;
        console.log("BNB spent for 200 USDT of tickets", spent);
        console.log("BTCB in pot", IERC20(BTCB).balanceOf(p));
        assertGt(spent, 0); // refunded the rest
        assertLt(spent, 1 ether);
        assertEq(IERC20(BTCB).balanceOf(p), oracle.convert(USDT, BTCB, 190e18));
        assertEq(mgr.referralEarnings(ref, USDT), 2e18);
        assertEq(address(mgr).balance + address(swapper).balance, 0);
        assertEq(IERC20(WBNB).balanceOf(address(swapper)), 0);
    }

    function test_fork_buyWithBtcbIntoUsdtPot() public {
        address p = _pool(USDT, USDT, 100e18);
        deal(BTCB, buyer, 1e18);
        vm.startPrank(buyer);
        IERC20(BTCB).approve(address(mgr), 1e18);
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(BTCB, 0.1e18, _path(BTCB, 500, USDT), ""), address(0));
        vm.stopPrank();
        console.log("BTCB spent for 200 USDT of tickets", 1e18 - IERC20(BTCB).balanceOf(buyer));
        assertEq(IERC20(USDT).balanceOf(p), 190e18); // 5% fee, the rest is the pot
        assertEq(IERC20(BTCB).balanceOf(address(mgr)) + IERC20(BTCB).balanceOf(address(swapper)), 0);
    }

    function test_fork_claimReferral() public {
        address p = _pool(USDT, BTCB, 100e18);
        deal(USDT, buyer, 1_000e18);
        vm.startPrank(buyer);
        IERC20(USDT).approve(address(mgr), type(uint256).max);
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(USDT, 250e18, _path(USDT, 500, BTCB), ""), ref);
        vm.stopPrank();
        vm.prank(ref);
        mgr.claimReferral(USDT);
        assertEq(IERC20(USDT).balanceOf(ref), 2e18);
    }

    /// the audit's scenario on the real chain. the ETH/BTCB 1% pool is (next to) empty: take it over, push its price
    /// to the bottom (about 0 BTCB per ETH) and leave it there for 30 minutes, so that even its 30 minute average,
    /// the price the old code read, says ETH is worth nothing. then a pool with ETH tickets and a BTCB pot is created
    /// and bought into. the pot still gets the full chainlink value, and routing a purchase through the hijacked pool
    /// only makes that purchase fail
    function test_fork_hijackedPoolDoesntChangeWhatThePotGets() public {
        IPancakeV3Pool hijacked = IPancakeV3Pool(IPancakeV3Factory(FACTORY).getPool(ETH, BTCB, 10000));
        assertEq(hijacked.token0(), ETH); // so its price is btcb per eth
        console.log("liquidity in the 1% ETH/BTCB pool before", hijacked.liquidity());

        deal(ETH, address(this), 10e18);
        hijacked.swap(address(this), true, 10e18, MIN_SQRT_RATIO + 1, "");
        (, int24 tick,,,,,) = hijacked.slot0();
        console.log("ETH it took to push the price to the bottom", 10e18 - IERC20(ETH).balanceOf(address(this)));
        assertLt(tick, -880000);

        skip(30 minutes);
        uint32[] memory ago = new uint32[](2);
        ago[0] = 30 minutes;
        (int56[] memory cumulative,) = hijacked.observe(ago);
        assertLt((cumulative[1] - cumulative[0]) / int56(uint56(30 minutes)), -880000); // the old code's price

        address p = _pool(ETH, BTCB, 0.05e18);
        uint256 owed = oracle.convert(ETH, BTCB, 0.095e18); // 2 tickets, 5% fee
        // what that eth is worth in btcb on the deep 0.05% pool
        uint256 market = _spot(IPancakeV3Factory(FACTORY).getPool(ETH, BTCB, 500)) * 0.095e18 / 1e18;
        console.log("BTCB the pot is owed", owed, "market value", market);
        assertApproxEqRel(owed, market, 0.02e18);

        deal(ETH, buyer, 1e18);
        vm.startPrank(buyer);
        IERC20(ETH).approve(address(mgr), type(uint256).max);
        // through the hijacked pool the btcb can't be bought: the buyer's purchase just fails
        vm.expectRevert();
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(ETH, 0.2e18, _path(ETH, 10000, BTCB), ""), ref);
        // through the deep pool the buyer pays about the ticket price, and the pot gets all it's owed
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(ETH, 0.2e18, _path(ETH, 500, BTCB), ""), ref);
        vm.stopPrank();

        assertEq(IERC20(BTCB).balanceOf(p), owed);
        assertEq(mgr.soldIntoPot(p), owed);
        uint256 spent = 1e18 - IERC20(ETH).balanceOf(buyer);
        console.log("ETH paid for 2 tickets of 0.05 ETH", spent);
        assertApproxEqRel(spent, 0.1e18, 0.02e18);
    }

    /// a manager whose oracle prices only USDT, both owned by `owner`
    function _managerWithUsdtFeedOnly(address owner) internal returns (PoolManager manager, ChainlinkPriceOracle o) {
        vm.startPrank(owner);
        o = new ChainlinkPriceOracle(owner);
        o.setFeed(USDT, USDT_USD, 1 hours);
        MockCoordSub coord = new MockCoordSub();
        manager = new PoolManager(owner, treasury, address(new Pool(address(coord), bytes32(0), 5)), address(coord), 5);
        manager.setSwapper(address(swapper));
        manager.setPriceOracle(address(o));
        o.setFeedAdder(address(manager));
        vm.stopPrank();
    }

    function _createPoolEnv(PoolManager manager, address pot) internal {
        vm.setEnv("POOL_MANAGER", vm.toString(address(manager)));
        vm.setEnv("PAYMENT_TOKEN", vm.toString(USDT));
        vm.setEnv("POT_CURRENCY", vm.toString(pot));
        vm.setEnv("TICKET_PRICE", "100000000000000000000");
    }

    /// script/CreatePool.s.sol sets the missing feed of a cross currency pool's token before creating the pool. one
    /// test for both cases: the script reads env vars, which are shared by tests running in parallel
    function test_fork_createPoolScriptSetsMissingFeed() public {
        // the oracle prices USDT but not BTCB: the script takes BTCB's feed from NetworkConfig
        (PoolManager manager, ChainlinkPriceOracle o) = _managerWithUsdtFeedOnly(msg.sender); // the script's sender
        _createPoolEnv(manager, BTCB);
        address p = new CreatePool().run();

        (AggregatorV3Interface feed, uint32 maxAge,,) = o.feeds(BTCB);
        assertEq(address(feed), BTC_USD);
        assertEq(maxAge, 10 minutes); // NetworkConfig's
        assertEq(manager.winfalls(p).currency, BTCB);
        assertEq(o.convert(USDT, BTCB, 47_000e18) / 1e17, oracle.convert(USDT, BTCB, 47_000e18) / 1e17);

        // adding a feed is up to the manager's admin, a pool creator can't
        (PoolManager other,) = _managerWithUsdtFeedOnly(makeAddr("someone else"));
        bytes32 creator = other.POOL_CREATOR_ROLE();
        vm.prank(makeAddr("someone else"));
        other.grantRole(creator, msg.sender);
        _createPoolEnv(other, ETH);
        CreatePool script = new CreatePool();
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, msg.sender, other.DEFAULT_ADMIN_ROLE()
            )
        );
        script.run();
    }

    function pancakeV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        if (amount0Delta > 0) IERC20(IPancakeV3Pool(msg.sender).token0()).transfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(IPancakeV3Pool(msg.sender).token1()).transfer(msg.sender, uint256(amount1Delta));
    }

    /// the real vrf coordinator: a request nobody answers blocks a subscription's consumer slots for good, and a new
    /// subscription gets the manager out of it
    function test_fork_newVrfSubscriptionReplacesAStuckOne() public {
        IVRFCoordinatorV2Plus coord = IVRFCoordinatorV2Plus(0xd691f04bc0C9a24Edb78af9E005Cf85768F694C9);
        uint256 oldSub = coord.createSubscription();
        mgr = new PoolManager(
            address(this), treasury, address(new Pool(address(coord), bytes32(0), oldSub)), address(coord), oldSub
        );
        coord.requestSubscriptionOwnerTransfer(oldSub, address(mgr));
        mgr.acceptVrfSubscription();

        address[] memory pools = new address[](3);
        vm.deal(buyer, 6);
        for (uint256 i; i < 3; i++) {
            pools[i] = _pool(address(0), address(0), 1);
            vm.prank(buyer);
            mgr.buyTickets{value: 2}(pools[i], _ids(1, 2), address(0));
        }
        (,,,, address[] memory consumers) = coord.getSubscription(oldSub);
        assertEq(consumers.length, 0); // open pools take no slot
        vm.warp(block.timestamp + 2 days);
        mgr.requestWinners(pools[0]); // unfunded, never answered
        mgr.requestWinners(pools[1]);
        vm.warp(block.timestamp + 300 days);
        vm.prank(address(mgr));
        vm.expectRevert(bytes4(keccak256("PendingRequestExists()")));
        coord.removeConsumer(oldSub, pools[0]);

        uint256 newSub = mgr.createVrfSubscription();
        (,,, address owner,) = coord.getSubscription(newSub);
        assertEq(owner, address(mgr));
        assertGt(mgr.requestWinners(pools[2]), 0);
        assertGt(mgr.requestWinners(pools[0]), 0); // and a stuck pool can be retried on it
        (,,,, consumers) = coord.getSubscription(newSub);
        assertEq(consumers.length, 2);

        mgr.setMinVrfBalance(1);
        vm.warp(block.timestamp + 10 minutes);
        vm.expectRevert(abi.encodeWithSelector(VRF_BALANCE_TOO_LOW.selector, 0, 1));
        mgr.requestWinners(pools[1]);
    }

    /// the real vrf coordinator frees a pool's consumer slot in the transaction that picks the winners
    function test_fork_drawFreesTheVrfSlot() public {
        IVRFCoordinatorV2Plus coord = IVRFCoordinatorV2Plus(0xd691f04bc0C9a24Edb78af9E005Cf85768F694C9);
        uint256 subId = coord.createSubscription();
        mgr = new PoolManager(
            address(this), treasury, address(new Pool(address(coord), bytes32(0), subId)), address(coord), subId
        );
        coord.requestSubscriptionOwnerTransfer(subId, address(mgr));
        mgr.acceptVrfSubscription();
        address p = _pool(address(0), address(0), 1);
        vm.deal(buyer, 2);
        vm.prank(buyer);
        mgr.buyTickets{value: 2}(p, _ids(1, 2), address(0));
        vm.warp(block.timestamp + 2 days);
        uint256 id = mgr.requestWinners(p);
        assertTrue(coord.pendingRequestExists(subId));

        // only chainlink's node can answer for real: do what fulfillRandomWords does, call the pool and count the
        // request as answered. ConsumerConfig is packed as active (bool), nonce (uint64), pendingReqCount (uint64)
        uint256[] memory words = new uint256[](1);
        words[0] = 42;
        vm.prank(address(coord));
        Pool(payable(p)).rawFulfillRandomWords(id, words);
        for (uint256 slot; slot < 20; slot++) {
            bytes32 key = keccak256(abi.encode(subId, keccak256(abi.encode(p, slot))));
            uint256 config = uint256(vm.load(address(coord), key));
            if (config >> 72 == 1) vm.store(address(coord), key, bytes32(config & type(uint72).max));
        }
        assertFalse(coord.pendingRequestExists(subId));

        assertEq(IPool(p).pickWinners().length, 1);
        (,,,, address[] memory consumers) = coord.getSubscription(subId);
        assertEq(consumers.length, 0);
        assertEq(mgr.vrfConsumers().length, 0);
    }
}
