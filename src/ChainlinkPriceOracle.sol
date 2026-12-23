// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {IPriceOracle} from "./interface/IPriceOracle.sol";

error INVALID_FEED();
error ONLY_FEED_ADDER();

/// @notice token prices from chainlink price feeds, every one of them in usd: converting between two tokens divides
///         their usd prices. chainlink aggregates many exchanges off chain, so no dex pool, and nothing done in the
///         transaction that reads it, can move the price
/// @dev a price is refused once its last update is older than its feed's maxAge, so purchases stop when a feed stops
///      updating rather than use an old price. the contract can't check that a feed is quoted in usd (BTC / USD,
///      USDT / USD, ...): the owner has to
contract ChainlinkPriceOracle is IPriceOracle, Ownable {
    uint8 public constant MAX_DECIMALS = 18;

    struct Feed {
        AggregatorV3Interface aggregator;
        /// the price is refused once its last update is older than this: the feed's heartbeat plus a margin
        uint32 maxAge;
        uint8 tokenDecimals;
        uint8 feedDecimals;
    }

    mapping(address token => Feed) public feeds;
    /// may give tokens without a feed one, but never change or remove a feed: the PoolManager, whose admin adds
    /// missing feeds while creating a pool. address(0) = nobody
    address public feedAdder;

    event FeedSet(address indexed token, address indexed aggregator, uint32 maxAge);
    event FeedRemoved(address indexed token);
    event FeedAdderSet(address indexed feedAdder);

    constructor(address initialOwner) Ownable(initialOwner) {}

    /// @notice prices `token` with the chainlink `aggregator` (its usd feed, the proxy address from chainlink's
    ///         docs). reads it once, so a wrong address or a dead feed fails here rather than at the first purchase
    function setFeed(address token, address aggregator, uint32 maxAge) external onlyOwner {
        _setFeed(token, aggregator, maxAge);
    }

    function setFeedAdder(address adder) external onlyOwner {
        feedAdder = adder;
        emit FeedAdderSet(adder);
    }

    /// @inheritdoc IPriceOracle
    function addMissingFeed(address token, address aggregator, uint32 maxAge) external returns (bool added) {
        require(msg.sender == feedAdder, ONLY_FEED_ADDER());
        if (address(feeds[token].aggregator) != address(0)) return false;
        _setFeed(token, aggregator, maxAge);
        return true;
    }

    function _setFeed(address token, address aggregator, uint32 maxAge) internal {
        require(token != address(0) && aggregator != address(0) && maxAge > 0, INVALID_FEED());
        uint8 tokenDecimals = IERC20Metadata(token).decimals();
        uint8 feedDecimals = AggregatorV3Interface(aggregator).decimals();
        require(tokenDecimals <= MAX_DECIMALS && feedDecimals <= MAX_DECIMALS, INVALID_FEED());
        feeds[token] = Feed(AggregatorV3Interface(aggregator), maxAge, tokenDecimals, feedDecimals);
        price(token);
        emit FeedSet(token, aggregator, maxAge);
    }

    /// @notice stops pricing `token`: purchases of pools that need its price revert until it gets a feed again
    function removeFeed(address token) external onlyOwner {
        delete feeds[token];
        emit FeedRemoved(token);
    }

    /// @notice usd price of one whole `token`, with `decimals` decimals
    function price(address token) public view returns (uint256 answer, uint8 decimals) {
        Feed memory f = feeds[token];
        require(address(f.aggregator) != address(0), NO_FEED(token));
        (, int256 a,, uint256 updatedAt,) = f.aggregator.latestRoundData();
        require(a > 0, INVALID_PRICE(token, a));
        require(updatedAt + f.maxAge >= block.timestamp, STALE_PRICE(token, updatedAt));
        return (uint256(a), f.feedDecimals);
    }

    /// @inheritdoc IPriceOracle
    /// @dev rounds down
    function convert(address tokenIn, address tokenOut, uint256 amount) external view returns (uint256) {
        if (tokenIn == tokenOut) return amount;
        (uint256 priceIn,) = price(tokenIn);
        (uint256 priceOut,) = price(tokenOut);
        // usd value: amount * priceIn / 10^(tokenIn + feedIn decimals) = out * priceOut / 10^(tokenOut + feedOut
        // decimals), so out = amount * priceIn * 10^decimalsOut / (priceOut * 10^decimalsIn)
        uint256 decimalsIn = uint256(feeds[tokenIn].tokenDecimals) + feeds[tokenIn].feedDecimals;
        uint256 decimalsOut = uint256(feeds[tokenOut].tokenDecimals) + feeds[tokenOut].feedDecimals;
        if (decimalsOut >= decimalsIn) {
            return Math.mulDiv(amount, priceIn * 10 ** (decimalsOut - decimalsIn), priceOut);
        }
        return Math.mulDiv(amount, priceIn, priceOut * 10 ** (decimalsIn - decimalsOut));
    }
}
