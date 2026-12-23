// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;
import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Pool} from "../src/Pool.sol";
import "../src/PoolManager.sol";
import {PancakeV3Swapper} from "../src/PancakeV3Swapper.sol";
import {ChainlinkPriceOracle, ONLY_FEED_ADDER} from "../src/ChainlinkPriceOracle.sol";
import {ISwapper} from "../src/interface/ISwapper.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IPriceOracle, FeedConfig} from "../src/interface/IPriceOracle.sol";
import {Winfall, Payment} from "../src/interface/IPoolManager.sol";
import {IV3SwapRouter} from "../src/interface/IV3SwapRouter.sol";
import {MockCoordSub} from "./Manager.t.sol";

contract Tok is ERC20 {
    constructor(string memory n) ERC20(n, n) {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }
}

/// chainlink aggregator stand in: latestRoundData() returns what was set last
contract MockFeed {
    uint8 public immutable decimals;
    int256 public answer;
    uint256 public updatedAt;

    constructor(uint8 d, int256 a) {
        decimals = d;
        set(a);
    }

    function set(int256 a) public {
        answer = a;
        updatedAt = block.timestamp;
    }

    function setUpdatedAt(uint256 t) external {
        updatedAt = t;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}

contract WNative is Tok {
    constructor() Tok("WBNB") {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 a) external {
        _burn(msg.sender, a);
        payable(msg.sender).transfer(a);
    }
}

/// pays amountIn * num / den of tokenOut per (tokenIn, tokenOut), like a market whose price is num/den, whatever path
/// it's given. stands in for whatever pools a buyer routes through, honest or planted
contract MockRouter {
    mapping(address => mapping(address => uint256[2])) public rate;
    bytes public lastPath;

    function setRate(address a, address b, uint256 n, uint256 d) external {
        rate[a][b] = [n, d];
    }

    function exactOutput(IV3SwapRouter.ExactOutputParams calldata p) external payable returns (uint256 amountIn) {
        lastPath = p.path;
        address tokenOut = address(bytes20(p.path[:20]));
        address tokenIn = address(bytes20(p.path[p.path.length - 20:]));
        uint256[2] memory r = rate[tokenIn][tokenOut];
        amountIn = (p.amountOut * r[1] + r[0] - 1) / r[0];
        require(amountIn <= p.amountInMaximum, "Too much requested");
        IERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        Tok(tokenOut).mint(p.recipient, p.amountOut);
    }
}

contract SwapTest is Test {
    Tok usdt;
    Tok btc;
    WNative wbnb;
    Tok doge;
    MockRouter router;
    MockFeed usdtFeed;
    MockFeed btcFeed;
    MockFeed bnbFeed;
    ChainlinkPriceOracle oracle;
    PancakeV3Swapper swapper;
    PoolManager mgr;
    address ref = address(0x5E5);
    address treasury = address(0x7EA);
    address buyer = address(0xB0B);

    function setUp() public {
        usdt = new Tok("USDT");
        btc = new Tok("BTCB");
        wbnb = new WNative();
        doge = new Tok("DOGE"); // no price feed
        router = new MockRouter();

        // chainlink: btc = 60000 usd, bnb = 600 usd, usdt = 1 usd
        usdtFeed = new MockFeed(8, 1e8);
        btcFeed = new MockFeed(8, 60000e8);
        bnbFeed = new MockFeed(8, 600e8);
        oracle = new ChainlinkPriceOracle(address(this));
        oracle.setFeed(address(usdt), address(usdtFeed), 1 hours);
        oracle.setFeed(address(btc), address(btcFeed), 1 hours);
        oracle.setFeed(address(wbnb), address(bnbFeed), 1 hours);

        swapper = new PancakeV3Swapper(address(router), address(wbnb));
        MockCoordSub coord = new MockCoordSub();
        Pool impl = new Pool(address(coord), bytes32(0), 5);
        mgr = new PoolManager(address(this), treasury, address(impl), address(coord), 5);
        mgr.setSwapper(address(swapper));
        mgr.setPriceOracle(address(oracle));

        // the market agrees with chainlink unless a test moves it
        router.setRate(address(usdt), address(btc), 1, 60000);
        router.setRate(address(btc), address(usdt), 60000, 1);
        router.setRate(address(wbnb), address(usdt), 600, 1);
        router.setRate(address(wbnb), address(btc), 1, 100);
        vm.deal(address(wbnb), 1_000_000 ether); // backing for withdraw of minted mock wbnb
        usdt.mint(buyer, 1_000_000e18);
        vm.prank(buyer);
        usdt.approve(address(mgr), type(uint256).max);
    }

    function _w(address pay, address pot) internal view returns (Winfall memory w) {
        uint256[] memory shares = new uint256[](1);
        shares[0] = 10_000;
        w.name = "BTC pot";
        w.ticketPrice = 100e18;
        w.paymentToken = pay;
        w.currency = pot;
        w.feeBps = 500;
        w.referralBps = 100;
        w.closeTime = block.timestamp + 2 days;
        w.winningShares = shares;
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
        return Payment({
            tokenIn: tokenIn, maxAmountIn: maxAmountIn, deadline: block.timestamp, potPath: potPath, feePath: feePath
        });
    }

    /// usdt -> btc through the usdt/btc pool, what a buyer paying usdt passes as potPath
    function _usdtBtc() internal view returns (bytes memory) {
        return _path(address(usdt), 500, address(btc));
    }

    // ---- cross currency pools: 100 usdt tickets, 5% fee, btc pot ----

    /// what the pot is owed for 2 tickets: the btc that 190 usdt are worth at chainlink's prices
    function _potAmount() internal view returns (uint256) {
        return oracle.convert(address(usdt), address(btc), 190e18);
    }

    function test_crossCurrencyPoolNeedsBuyTicketsWith() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        vm.prank(buyer);
        vm.expectRevert(USE_BUY_TICKETS_WITH.selector); // no price limit, no market purchase
        mgr.buyTickets(p, _ids(1, 2), ref);
        vm.prank(buyer);
        vm.expectRevert(USE_BUY_TICKETS_WITH.selector); // same for buying them for someone else
        mgr.buyTicketsFor(p, _ids(1, 2), address(0xF12), ref);
    }

    function test_payInPaymentToken_potGetsTheOracleAmount() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        uint256 owed = _potAmount();
        assertEq(owed, uint256(190e18) / 60000); // 190 usd of btc at 60000, no rounding beyond the last wei

        uint256 before = usdt.balanceOf(buyer);
        vm.prank(buyer);
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(usdt), 250e18, _usdtBtc(), ""), ref);

        assertEq(btc.balanceOf(p), owed); // exactly what it's owed
        assertEq(mgr.soldIntoPot(p), owed);
        assertEq(usdt.balanceOf(treasury), 8e18); // 10 usdt fee, 2 of it to the referrer
        assertEq(mgr.referralEarnings(ref, address(usdt)), 2e18);
        // the buyer paid the fee plus what the btc cost on the market, the rest of the 250 came back
        uint256 spent = before - usdt.balanceOf(buyer);
        assertEq(spent, 10e18 + owed * 60000);
        assertApproxEqRel(spent, 200e18, 0.0001e18);
        assertEq(Pool(payable(p)).ownerOf(2), buyer);
        assertEq(router.lastPath(), _path(address(btc), 500, address(usdt))); // swapped along the buyer's path
        _assertNothingLeft();
    }

    /// the audit's attack: the pool a purchase is priced and bought through says the payment token is worth next
    /// to nothing in the pot currency. no dex price goes into what the pot is owed any more, so the planted pool
    /// can't shrink it: the pot still gets its full chainlink amount whatever pool the buyer swaps through
    function test_poolPricesDontChangeWhatThePotIsOwed() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        uint256 owed = _potAmount();
        bytes memory planted = _path(address(usdt), 10000, address(btc));

        // the planted pool sells btc 1000x below its price. in a real pool that btc is the attacker's own liquidity,
        // so routing through it means paying the pot with their own btc
        router.setRate(address(usdt), address(btc), 1000, 60000);
        vm.prank(buyer);
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(usdt), 250e18, planted, ""), ref);
        assertEq(btc.balanceOf(p), owed); // all 190 usdt worth, not dust
        assertEq(mgr.soldIntoPot(p), owed);

        // and the other way round, btc 1000x above its price: the buyer's own limit stops it, nothing is shortchanged
        router.setRate(address(usdt), address(btc), 1, 60000 * 1000);
        vm.prank(buyer);
        vm.expectRevert(bytes("Too much requested"));
        mgr.buyTicketsWith(p, _ids(3, 4), _pay(address(usdt), 250e18, planted, ""), ref);
        assertEq(btc.balanceOf(p), owed);
        _assertNothingLeft();
    }

    /// a moved market can't shortchange the pot and can't block the purchase: it only changes what the buyer pays
    function test_marketPriceOnlyChangesWhatTheBuyerPays() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        uint256 owed = _potAmount();

        router.setRate(address(usdt), address(btc), 98, 100 * 60000); // btc 2% more expensive than chainlink says
        uint256 before = usdt.balanceOf(buyer);
        vm.prank(buyer);
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(usdt), 250e18, _usdtBtc(), ""), ref);
        assertEq(btc.balanceOf(p), owed); // the pot still gets all of it
        uint256 spent = before - usdt.balanceOf(buyer);
        assertGt(spent, 203e18); // 10 + 190 / 0.98
        assertLt(spent, 204.5e18);

        vm.prank(buyer); // the buyer's own limit is the only thing that stops a purchase: the pot's btc fits in 201,
        vm.expectPartialRevert(MAX_AMOUNT_IN_EXCEEDED.selector); // the 10 usdt fee on top doesn't
        mgr.buyTicketsWith(p, _ids(3, 4), _pay(address(usdt), 201e18, _usdtBtc(), ""), ref);
        vm.prank(buyer); // and a limit below the btc's cost stops it at the swap
        vm.expectRevert(bytes("Too much requested"));
        mgr.buyTicketsWith(p, _ids(3, 4), _pay(address(usdt), 190e18, _usdtBtc(), ""), ref);

        router.setRate(address(usdt), address(btc), 102, 100 * 60000); // btc 2% cheaper than chainlink says
        before = usdt.balanceOf(buyer);
        vm.prank(buyer);
        mgr.buyTicketsWith(p, _ids(3, 4), _pay(address(usdt), 250e18, _usdtBtc(), ""), ref);
        assertEq(btc.balanceOf(p), 2 * owed);
        assertLt(before - usdt.balanceOf(buyer), 197e18); // 10 + 190 / 1.02
        _assertNothingLeft();
    }

    /// paying with the pot currency: the pot part isn't swapped, only the fee is
    function test_payWithPotCurrency() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        uint256 owed = _potAmount();
        btc.mint(buyer, 1e18);
        vm.startPrank(buyer);
        btc.approve(address(mgr), 1e18);
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(btc), 0.01e18, "", _path(address(btc), 500, address(usdt))), ref);
        vm.stopPrank();
        assertEq(btc.balanceOf(p), owed);
        uint256 feeCost = (uint256(10e18) + 59999) / 60000; // 10 usdt of fee bought with btc
        assertEq(btc.balanceOf(buyer), 1e18 - owed - feeCost);
        assertEq(usdt.balanceOf(treasury), 8e18);
        assertEq(mgr.referralEarnings(ref, address(usdt)), 2e18);
        _assertNothingLeft();
    }

    /// paying with a third token: it buys the pot's btc and the fee's usdt, each along its own path
    function test_payWithWbnbToken() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        uint256 owed = _potAmount();
        wbnb.mint(buyer, 5e18);
        vm.startPrank(buyer);
        wbnb.approve(address(mgr), 5e18);
        bytes memory potPath = _path(address(wbnb), 2500, address(btc));
        bytes memory feePath = _path(address(wbnb), 500, address(usdt));
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(wbnb), 1e18, potPath, feePath), ref); // ~1/3 bnb needed
        vm.stopPrank();
        uint256 spent = owed * 100 + (uint256(10e18) + 599) / 600; // btc at 100 bnb, fee at 600 usdt per bnb
        assertEq(wbnb.balanceOf(buyer), 5e18 - spent); // unspent refunded
        assertEq(btc.balanceOf(p), owed);
        assertEq(usdt.balanceOf(treasury), 8e18);
        assertEq(mgr.referralEarnings(ref, address(usdt)), 2e18);
        assertEq(Pool(payable(p)).ownerOf(1), buyer);
        _assertNothingLeft();
    }

    function test_payWithNativeBnb() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        uint256 owed = _potAmount();
        vm.deal(buyer, 1 ether);
        vm.prank(buyer);
        mgr.buyTicketsWith{value: 1 ether}(
            p,
            _ids(1, 2),
            _pay(
                address(0),
                1 ether,
                _path(address(wbnb), 2500, address(btc)), // native pays start at wbnb
                _path(address(wbnb), 500, address(usdt))
            ),
            ref
        );
        assertEq(buyer.balance, 1 ether - owed * 100 - (uint256(10e18) + 599) / 600); // native refund
        assertEq(btc.balanceOf(p), owed);
        assertEq(usdt.balanceOf(treasury), 8e18);
        _assertNothingLeft();
    }

    /// native bnb into a wbnb pot: the pot part is only wrapped (its path is ignored), the fee is swapped
    function test_payNativeIntoWrappedNativePot() public {
        address p = mgr.createPool("BNB", _w(address(usdt), address(wbnb)), new FeedConfig[](0));
        uint256 owed = oracle.convert(address(usdt), address(wbnb), 190e18);
        assertEq(owed, uint256(190e18) / 600);
        vm.deal(buyer, 1 ether);
        vm.prank(buyer);
        mgr.buyTicketsWith{value: 1 ether}(
            p, _ids(1, 2), _pay(address(0), 1 ether, "", _path(address(wbnb), 500, address(usdt))), ref
        );
        assertEq(wbnb.balanceOf(p), owed);
        assertEq(buyer.balance, 1 ether - owed - (uint256(10e18) + 599) / 600);
        assertEq(usdt.balanceOf(treasury), 8e18);
        _assertNothingLeft();
    }

    // ---- the price oracle ----

    /// a price older than its feed's max age isn't used: no new pool, no purchase, until the feed updates again
    function test_stalePriceStopsPurchasesAndPoolCreation() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        skip(1 hours + 1);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(IPriceOracle.STALE_PRICE.selector, address(usdt), 1));
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(usdt), 250e18, _usdtBtc(), ""), ref);
        vm.expectPartialRevert(IPriceOracle.STALE_PRICE.selector);
        mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));

        usdtFeed.set(1e8);
        btcFeed.set(60000e8);
        vm.prank(buyer);
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(usdt), 250e18, _usdtBtc(), ""), ref);
        assertEq(btc.balanceOf(p), _potAmount());
    }

    /// a pot currency without a feed can't get a pool, and a price so far off that the pot would get 0 is refused
    function test_noFeedOrZeroPotAmountIsRefused() public {
        vm.expectRevert(abi.encodeWithSelector(IPriceOracle.NO_FEED.selector, address(doge)));
        mgr.createPool("DOGE", _w(address(usdt), address(doge)), new FeedConfig[](0));

        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        btcFeed.set(1e60); // 190 usdt would buy 0 btc
        vm.prank(buyer);
        vm.expectRevert(ZERO_POT_AMOUNT.selector);
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(usdt), 250e18, _usdtBtc(), ""), ref);
        vm.expectRevert(ZERO_POT_AMOUNT.selector);
        mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
    }

    /// pools use the manager's current oracle, so switching it moves every pool to the new prices
    function test_switchingTheOracleAppliesToExistingPools() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        ChainlinkPriceOracle next = new ChainlinkPriceOracle(address(this));
        next.setFeed(address(usdt), address(usdtFeed), 1 hours);
        next.setFeed(address(btc), address(new MockFeed(8, 50000e8)), 1 hours);
        mgr.setPriceOracle(address(next));
        router.setRate(address(usdt), address(btc), 1, 50000);
        vm.prank(buyer);
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(usdt), 250e18, _usdtBtc(), ""), ref);
        assertEq(btc.balanceOf(p), uint256(190e18) / 50000);
    }

    // ---- adding missing feeds while creating a pool ----

    function _feeds(address token, MockFeed feed) internal pure returns (FeedConfig[] memory f) {
        f = new FeedConfig[](1);
        f[0] = FeedConfig(token, address(feed), 1 hours);
    }

    function test_createPoolAddsTheMissingFeed() public {
        oracle.setFeedAdder(address(mgr));
        address p =
            mgr.createPool("DOGE", _w(address(usdt), address(doge)), _feeds(address(doge), new MockFeed(8, 0.1e8)));
        assertEq(mgr.winfalls(p).currency, address(doge));
        assertEq(oracle.convert(address(usdt), address(doge), 1e18), 10e18);
        mgr.createPool("DOGE", _w(address(usdt), address(doge)), new FeedConfig[](0)); // the feed stays, later pools need nothing
    }

    /// a pool already priced with a feed can't have it swapped by creating another pool
    function test_createPoolNeverReplacesAFeed() public {
        oracle.setFeedAdder(address(mgr));
        uint256 owed = _potAmount();
        mgr.createPool("BTC", _w(address(usdt), address(btc)), _feeds(address(btc), new MockFeed(8, 1e20)));
        assertEq(_potAmount(), owed);
    }

    function test_createPoolRejectsFeeds() public {
        FeedConfig[] memory f = _feeds(address(doge), new MockFeed(8, 0.1e8));
        Winfall memory w = _w(address(usdt), address(doge));
        vm.expectRevert(ONLY_FEED_ADDER.selector); // the oracle's owner hasn't allowed this manager
        mgr.createPool("DOGE", w, f);
        oracle.setFeedAdder(address(mgr));

        // a pool creator who isn't admin can't pick feeds
        mgr.grantRole(mgr.POOL_CREATOR_ROLE(), buyer);
        vm.prank(buyer);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, buyer, bytes32(0))
        );
        mgr.createPool("DOGE", w, f);

        // only feeds of the pool's own tokens, and none at all when the pot is in the payment token
        vm.expectRevert(abi.encodeWithSelector(UNEXPECTED_FEED.selector, address(doge)));
        mgr.createPool("BTC", _w(address(usdt), address(btc)), f);
        vm.expectRevert(abi.encodeWithSelector(UNEXPECTED_FEED.selector, address(doge)));
        mgr.createPool("DOGE", _w(address(doge), address(doge)), f);

        vm.prank(buyer);
        vm.expectRevert();
        oracle.setFeedAdder(buyer);
    }

    // ---- config ----

    function test_configChecks() public {
        vm.expectRevert(NATIVE_SWAP_UNSUPPORTED.selector);
        mgr.createPool("X", _w(address(usdt), address(0)), new FeedConfig[](0));
        vm.expectRevert(ZERO_ADDRESS.selector);
        mgr.setPriceOracle(address(0));
        vm.startPrank(buyer);
        vm.expectRevert();
        mgr.setSwapper(address(1));
        vm.expectRevert();
        mgr.setPriceOracle(address(1));
        vm.stopPrank();
    }

    function test_swapperAndOracleNeededForCrossCurrencyPools() public {
        MockCoordSub coord = new MockCoordSub();
        PoolManager bare = new PoolManager(
            address(this), treasury, address(new Pool(address(coord), bytes32(0), 5)), address(coord), 5
        );
        vm.expectRevert(SWAPPER_NOT_SET.selector);
        bare.createPool("X", _w(address(usdt), address(btc)), new FeedConfig[](0));
        bare.setSwapper(address(swapper));
        vm.expectRevert(PRICE_ORACLE_NOT_SET.selector);
        bare.createPool("X", _w(address(usdt), address(btc)), new FeedConfig[](0));
        bare.setPriceOracle(address(oracle));
        bare.createPool("X", _w(address(usdt), address(btc)), new FeedConfig[](0));
        // same currency pools need neither
        PoolManager plain = new PoolManager(
            address(this), treasury, address(new Pool(address(coord), bytes32(0), 5)), address(coord), 5
        );
        plain.createPool("X", _w(address(usdt), address(usdt)), new FeedConfig[](0));
    }

    function test_buyWithRejects() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        wbnb.mint(buyer, 5e18);
        btc.mint(buyer, 1e18);
        bytes memory wbnbBtc = _path(address(wbnb), 2500, address(btc));
        bytes memory wbnbUsdt = _path(address(wbnb), 500, address(usdt));
        vm.startPrank(buyer);
        wbnb.approve(address(mgr), 5e18);
        btc.approve(address(mgr), 1e18);
        vm.expectRevert(bytes("Too much requested")); // max below what the pot's btc costs
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(wbnb), 0.3e18, wbnbBtc, wbnbUsdt), ref);
        uint256 owed = _potAmount();
        vm.expectRevert(abi.encodeWithSelector(MAX_AMOUNT_IN_EXCEEDED.selector, owed - 1, owed)); // same, no swap
        mgr.buyTicketsWith(
            p, _ids(1, 2), _pay(address(btc), owed - 1, "", _path(address(btc), 500, address(usdt))), ref
        );
        Payment memory late = _pay(address(wbnb), 1e18, wbnbBtc, wbnbUsdt);
        late.deadline = block.timestamp - 1;
        vm.expectRevert(EXPIRED.selector);
        mgr.buyTicketsWith(p, _ids(1, 2), late, ref);
        vm.deal(buyer, 1 ether);
        vm.expectRevert(abi.encodeWithSelector(WRONG_PAYMENT.selector, 2 ether, 1 ether));
        mgr.buyTicketsWith{value: 1 ether}(p, _ids(1, 2), _pay(address(0), 2 ether, wbnbBtc, wbnbUsdt), ref);
        vm.stopPrank();
        assertEq(btc.balanceOf(p), 0); // nothing went through
        assertEq(wbnb.balanceOf(buyer), 5e18);
    }

    /// a path has to run from what's paid with to what's bought, in the router's packed format
    function test_invalidPathsAreRejected() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        wbnb.mint(buyer, 5e18);
        bytes memory wbnbUsdt = _path(address(wbnb), 500, address(usdt));
        bytes[5] memory bad = [
            bytes(""), // a swap is needed
            _path(address(usdt), 500, address(btc)), // starts at another token
            _path(address(wbnb), 500, address(usdt)), // ends at another token
            abi.encodePacked(address(wbnb), uint24(500), address(btc), uint8(1)), // not hops of 23 bytes
            abi.encodePacked(address(wbnb), uint24(500)) // too short
        ];
        vm.startPrank(buyer);
        wbnb.approve(address(mgr), 5e18);
        for (uint256 i = 0; i < bad.length; i++) {
            vm.expectRevert(ISwapper.INVALID_PATH.selector);
            mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(wbnb), 1e18, bad[i], wbnbUsdt), ref);
        }
        vm.deal(buyer, 1 ether); // native payments route from wbnb, not address(0)
        vm.expectRevert(ISwapper.INVALID_PATH.selector);
        mgr.buyTicketsWith{value: 1 ether}(
            p, _ids(1, 2), _pay(address(0), 1 ether, _path(address(0), 2500, address(btc)), wbnbUsdt), ref
        );
        vm.stopPrank();
    }

    // ---- same currency pools paid with another token ----

    function test_sameCurrencyPoolPaidWithNative() public {
        address p = mgr.createPool("USDT", _w(address(usdt), address(usdt)), new FeedConfig[](0));
        vm.deal(buyer, 1 ether);
        vm.prank(buyer);
        mgr.buyTicketsWith{value: 1 ether}(
            p, _ids(1, 2), _pay(address(0), 1 ether, _path(address(wbnb), 500, address(usdt)), ""), ref
        );
        assertEq(usdt.balanceOf(p), 190e18);
        assertEq(buyer.balance, 1 ether - (uint256(200e18) + 599) / 600);
        assertEq(usdt.balanceOf(treasury), 8e18);
        vm.prank(buyer); // paying in the pool's own token is what buyTickets is for
        vm.expectRevert(USE_BUY_TICKETS.selector);
        mgr.buyTicketsWith(p, _ids(3, 4), _pay(address(usdt), 250e18, "", ""), ref);
        _assertNothingLeft();
    }

    function test_twoHopExactOutUsesReversedPath() public {
        address p = mgr.createPool("USDT", _w(address(usdt), address(usdt)), new FeedConfig[](0));
        router.setRate(address(doge), address(usdt), 1, 10); // 1 doge = 0.1 usdt
        doge.mint(buyer, 10_000e18);
        bytes memory path = abi.encodePacked(address(doge), uint24(10000), address(wbnb), uint24(500), address(usdt));
        vm.startPrank(buyer);
        doge.approve(address(mgr), 10_000e18);
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(doge), 3_000e18, path, ""), ref);
        vm.stopPrank();
        assertEq(
            router.lastPath(), abi.encodePacked(address(usdt), uint24(500), address(wbnb), uint24(10000), address(doge))
        );
        assertEq(doge.balanceOf(buyer), 10_000e18 - 2_000e18);
    }

    // ---- airdrops ----

    /// usdt tickets, btc pot: the seeded btc is valued in usdt at the oracle to size the airdrop allowance
    function test_airdropAllowanceValuesSeedAtOraclePrice() public {
        address p = mgr.createPool("BTC", _w(address(usdt), address(btc)), new FeedConfig[](0));
        assertEq(mgr.airdropsLeft(p), 0);
        btc.mint(p, 1e18); // seeded: 1 btc = 60000 usdt = 600 tickets of 100 usdt
        assertEq(mgr.airdropsLeft(p), 600);

        vm.prank(buyer); // sales put btc in the pot too, but only the seed counts
        mgr.buyTicketsWith(p, _ids(1, 2), _pay(address(usdt), 250e18, _usdtBtc(), ""), ref);
        assertEq(mgr.soldIntoPot(p), _potAmount());
        assertEq(mgr.seededPot(p), 1e18);
        assertEq(mgr.airdropsLeft(p), 600);

        address[] memory tos = new address[](1);
        uint256[] memory ids = new uint256[](1);
        tos[0] = buyer;
        ids[0] = 777;
        mgr.airdrop(p, tos, ids);
        assertEq(Pool(payable(p)).ownerOf(777), buyer);
        assertEq(mgr.airdropsLeft(p), 599);
    }

    /// neither contract keeps the buyer's money or an open approval, only unclaimed referral earnings stay
    function _assertNothingLeft() internal view {
        assertEq(
            usdt.balanceOf(address(mgr)) + usdt.balanceOf(address(swapper)), mgr.referralEarnings(ref, address(usdt))
        );
        assertEq(wbnb.balanceOf(address(mgr)) + wbnb.balanceOf(address(swapper)), 0);
        assertEq(btc.balanceOf(address(mgr)) + btc.balanceOf(address(swapper)), 0);
        assertEq(address(mgr).balance + address(swapper).balance, 0);
        assertEq(wbnb.allowance(address(mgr), address(swapper)) + wbnb.allowance(address(swapper), address(router)), 0);
        assertEq(usdt.allowance(address(mgr), address(swapper)) + usdt.allowance(address(swapper), address(router)), 0);
        assertEq(btc.allowance(address(mgr), address(swapper)) + btc.allowance(address(swapper), address(router)), 0);
    }
}
