// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;
import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ChainlinkPriceOracle, INVALID_FEED} from "../src/ChainlinkPriceOracle.sol";
import {IPriceOracle} from "../src/interface/IPriceOracle.sol";
import {Tok, MockFeed} from "./Swap.t.sol";

contract Tok6 is Tok {
    constructor() Tok("USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

contract PriceOracleTest is Test {
    ChainlinkPriceOracle oracle;
    Tok btc;
    Tok usdt;
    Tok6 usdc;
    MockFeed btcFeed;
    MockFeed usdtFeed;
    MockFeed usdcFeed;

    function setUp() public {
        vm.warp(1_000_000);
        oracle = new ChainlinkPriceOracle(address(this));
        btc = new Tok("BTCB");
        usdt = new Tok("USDT");
        usdc = new Tok6();
        btcFeed = new MockFeed(8, 60000e8);
        usdtFeed = new MockFeed(8, 1e8);
        usdcFeed = new MockFeed(18, 1e18); // a feed with other decimals than the usual 8
        oracle.setFeed(address(btc), address(btcFeed), 1 hours);
        oracle.setFeed(address(usdt), address(usdtFeed), 1 hours);
        oracle.setFeed(address(usdc), address(usdcFeed), 1 hours);
    }

    function test_convertsThroughUsdPrices() public view {
        assertEq(oracle.convert(address(btc), address(usdt), 1e18), 60000e18);
        assertEq(oracle.convert(address(usdt), address(btc), 60000e18), 1e18);
        assertEq(oracle.convert(address(usdt), address(btc), 30e18), 0.0005e18);
        (uint256 answer, uint8 decimals) = oracle.price(address(btc));
        assertEq(answer, 60000e8);
        assertEq(decimals, 8);
    }

    /// token decimals and feed decimals both scale the result: 6 decimal usdc priced by an 18 decimal feed
    function test_tokenAndFeedDecimals() public view {
        assertEq(oracle.convert(address(usdc), address(usdt), 1e6), 1e18);
        assertEq(oracle.convert(address(usdt), address(usdc), 1e18), 1e6);
        assertEq(oracle.convert(address(btc), address(usdc), 1e18), 60000e6);
        assertEq(oracle.convert(address(usdc), address(btc), 60000e6), 1e18);
    }

    /// a depegged stablecoin is worth less: the oracle doesn't assume 1 usd
    function test_usesEveryTokensOwnPrice() public {
        usdtFeed.set(0.98e8);
        assertEq(oracle.convert(address(usdt), address(usdc), 100e18), 98e6);
    }

    function test_sameTokenNeedsNoFeed() public view {
        assertEq(oracle.convert(address(0xD06E), address(0xD06E), 123), 123);
    }

    function test_refusesMissingStaleOrInvalidPrices() public {
        vm.expectRevert(abi.encodeWithSelector(IPriceOracle.NO_FEED.selector, address(0xD06E)));
        oracle.convert(address(0xD06E), address(usdt), 1e18);

        skip(1 hours); // exactly max age old is still fine
        oracle.convert(address(btc), address(usdt), 1e18);
        skip(1);
        vm.expectRevert(abi.encodeWithSelector(IPriceOracle.STALE_PRICE.selector, address(btc), 1_000_000));
        oracle.convert(address(btc), address(usdt), 1e18);

        usdtFeed.set(1e8); // only btc's price is wrong from here on
        btcFeed.set(0);
        vm.expectRevert(abi.encodeWithSelector(IPriceOracle.INVALID_PRICE.selector, address(btc), int256(0)));
        oracle.convert(address(btc), address(usdt), 1e18);
        btcFeed.set(-1);
        vm.expectRevert(abi.encodeWithSelector(IPriceOracle.INVALID_PRICE.selector, address(btc), int256(-1)));
        oracle.convert(address(usdt), address(btc), 1e18);
        btcFeed.set(60000e8);
        btcFeed.setUpdatedAt(0); // a round that never completed
        vm.expectPartialRevert(IPriceOracle.STALE_PRICE.selector);
        oracle.convert(address(usdt), address(btc), 1e18);
    }

    function test_setFeedChecks() public {
        Tok eth = new Tok("ETH");
        MockFeed ethFeed = new MockFeed(8, 3000e8);
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBAD)));
        oracle.setFeed(address(eth), address(ethFeed), 1 hours);

        vm.expectRevert(INVALID_FEED.selector);
        oracle.setFeed(address(0), address(ethFeed), 1 hours);
        vm.expectRevert(INVALID_FEED.selector);
        oracle.setFeed(address(eth), address(0), 1 hours);
        vm.expectRevert(INVALID_FEED.selector);
        oracle.setFeed(address(eth), address(ethFeed), 0);
        MockFeed tooPrecise = new MockFeed(19, 3000e19);
        vm.expectRevert(INVALID_FEED.selector);
        oracle.setFeed(address(eth), address(tooPrecise), 1 hours);

        // a dead or stale feed is refused when it's set, not at the first purchase
        MockFeed dead = new MockFeed(8, 0);
        vm.expectRevert(abi.encodeWithSelector(IPriceOracle.INVALID_PRICE.selector, address(eth), int256(0)));
        oracle.setFeed(address(eth), address(dead), 1 hours);
        ethFeed.setUpdatedAt(block.timestamp - 2 hours);
        vm.expectPartialRevert(IPriceOracle.STALE_PRICE.selector);
        oracle.setFeed(address(eth), address(ethFeed), 1 hours);
        oracle.setFeed(address(eth), address(ethFeed), 3 hours); // fine with a longer max age

        (, uint32 maxAge, uint8 tokenDecimals, uint8 feedDecimals) = oracle.feeds(address(eth));
        assertEq(maxAge, 3 hours);
        assertEq(tokenDecimals, 18);
        assertEq(feedDecimals, 8);
    }

    function test_removeFeed() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBAD)));
        oracle.removeFeed(address(btc));
        oracle.removeFeed(address(btc));
        vm.expectRevert(abi.encodeWithSelector(IPriceOracle.NO_FEED.selector, address(btc)));
        oracle.convert(address(btc), address(usdt), 1e18);
    }
}
