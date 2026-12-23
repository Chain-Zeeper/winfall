// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import {Script, console} from "forge-std/Script.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {PoolManager} from "../src/PoolManager.sol";
import {ChainlinkPriceOracle} from "../src/ChainlinkPriceOracle.sol";
import {Winfall} from "../src/interface/IPoolManager.sol";
import {FeedConfig} from "../src/interface/IPriceOracle.sol";
import {NetworkConfig} from "./NetworkConfig.sol";

/// @notice creates one winfall pool through a deployed PoolManager. the sender needs POOL_CREATOR_ROLE.
///
///         forge script script/CreatePool.s.sol --rpc-url bsc_testnet --broadcast --account <keystore>
///
///         env:
///           POOL_MANAGER     required
///           POOL_NAME        default "Winfall"
///           POOL_SYMBOL      default "WIN"
///           TICKET_PRICE     default 0.001 ether (in the payment token's smallest unit)
///           PAYMENT_TOKEN    default address(0) = native bnb
///           POT_CURRENCY     default = PAYMENT_TOKEN. if different, the pot is owed the pot's share in POT_CURRENCY
///                            at the price oracle, so both tokens need a chainlink feed there. a missing one is set
///                            in the same transaction (createPool's feeds): the feed in PAYMENT_TOKEN_FEED / POT_CURRENCY_FEED if given,
///                            otherwise the one NetworkConfig knows for the token. that needs the sender to be the
///                            manager's admin
///           PAYMENT_TOKEN_FEED, POT_CURRENCY_FEED
///                            optional, the token's chainlink usd feed (proxy address), only used when the oracle
///                            has no feed for it yet. with PAYMENT_TOKEN_FEED_MAX_AGE / POT_CURRENCY_FEED_MAX_AGE
///                            (seconds, default 1 hour: the feed's heartbeat plus a margin)
///           DURATION         default 1 days, seconds the pool sells tickets for (e.g. 600 for a quick testnet round)
///           FEE_BPS          default 500   (5% protocol fee, the rest of the price goes into the pot)
///           REFERRAL_BPS     default 100   (1% of the price to the buyer's referrer, taken out of that fee)
///           WINNING_SHARES   default "7000,3000". prize split in bps, comma separated, has to add up to 10000
///           DIFFICULTIES     default "" (every position always won). bps per position, comma separated, max 9000
contract CreatePool is Script, NetworkConfig {
    function run() external returns (address pool) {
        PoolManager manager = PoolManager(payable(vm.envAddress("POOL_MANAGER")));

        Winfall memory w;
        w.name = vm.envOr("POOL_NAME", string("Winfall"));
        w.ticketPrice = vm.envOr("TICKET_PRICE", uint256(0.001 ether));
        w.paymentToken = vm.envOr("PAYMENT_TOKEN", address(0));
        w.currency = vm.envOr("POT_CURRENCY", w.paymentToken);
        w.feeBps = uint16(vm.envOr("FEE_BPS", uint256(500)));
        w.referralBps = uint16(vm.envOr("REFERRAL_BPS", uint256(100)));
        w.closeTime = block.timestamp + vm.envOr("DURATION", uint256(1 days));

        uint256[] memory defaultShares = new uint256[](2);
        defaultShares[0] = 7_000;
        defaultShares[1] = 3_000;
        w.winningShares = vm.envOr("WINNING_SHARES", ",", defaultShares);

        uint256[] memory difficulties = vm.envOr("DIFFICULTIES", ",", new uint256[](0));
        w.difficultiesBps = new uint16[](difficulties.length);
        for (uint256 i = 0; i < difficulties.length; i++) {
            w.difficultiesBps[i] = uint16(difficulties[i]);
        }

        string memory symbol = vm.envOr("POOL_SYMBOL", string("WIN"));
        // what the pot is owed is priced with both tokens' feeds, a pool with one token needs none
        FeedConfig[] memory feeds;
        if (w.paymentToken != w.currency) feeds = _missingFeeds(manager, w);

        vm.startBroadcast();
        pool = manager.createPool(symbol, w, feeds);
        vm.stopBroadcast();

        console.log("pool        ", pool);
        console.log("close time  ", w.closeTime);
        console.log("positions   ", w.winningShares.length);
        address compliance = manager.compliance();
        if (compliance == address(0)) console.log("KYC          OFF: prizes are paid to anyone");
        else console.log("KYC          ON, Compliance", compliance);
        for (uint256 i = 0; i < feeds.length; i++) {
            console.log("feed added  ", feeds[i].token, feeds[i].aggregator, feeds[i].maxAge);
        }
    }

    /// @dev the feeds the oracle is missing for the pool's two tokens
    function _missingFeeds(PoolManager manager, Winfall memory w) internal view returns (FeedConfig[] memory feeds) {
        ChainlinkPriceOracle oracle = ChainlinkPriceOracle(address(manager.priceOracle()));
        require(address(oracle) != address(0), "the manager has no price oracle, call setPriceOracle first");
        bool payment = _isMissing(oracle, w.paymentToken);
        bool pot = _isMissing(oracle, w.currency);
        feeds = new FeedConfig[]((payment ? 1 : 0) + (pot ? 1 : 0));
        if (payment) feeds[0] = _feedFor(w.paymentToken, "PAYMENT_TOKEN_FEED");
        if (pot) feeds[feeds.length - 1] = _feedFor(w.currency, "POT_CURRENCY_FEED");
    }

    function _isMissing(ChainlinkPriceOracle oracle, address token) internal view returns (bool) {
        (AggregatorV3Interface current,,,) = oracle.feeds(token);
        return address(current) == address(0);
    }

    /// @dev the feed in env `envName` (max age in `<envName>_MAX_AGE`, default 1 hour), otherwise the one
    ///      NetworkConfig knows for the token
    function _feedFor(address token, string memory envName) internal view returns (FeedConfig memory) {
        address feed = vm.envOr(envName, address(0));
        if (feed != address(0)) {
            return FeedConfig(token, feed, uint32(vm.envOr(string.concat(envName, "_MAX_AGE"), uint256(1 hours))));
        }
        PriceFeed[] memory known = _priceFeeds();
        for (uint256 i = 0; i < known.length; i++) {
            if (known[i].token == token) return FeedConfig(token, known[i].feed, known[i].maxAge);
        }
        revert(string.concat("the oracle has no feed for ", vm.toString(token), " and none is known: set ", envName));
    }
}
