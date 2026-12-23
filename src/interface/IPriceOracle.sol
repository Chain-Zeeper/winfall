// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

/// @notice a token's price feed, for PoolManager.createPool
struct FeedConfig {
    address token;
    /// the token's chainlink usd feed (proxy address)
    address aggregator;
    /// seconds after which its price counts as stale: the feed's heartbeat plus a margin
    uint32 maxAge;
}

/// @notice what PoolManager needs to price a pot in another currency than its tickets: a reference price from
///         outside the dex the purchase swaps on, so nothing anyone does on that dex can move what a pot is owed
interface IPriceOracle {
    error NO_FEED(address token);
    error STALE_PRICE(address token, uint256 updatedAt);
    error INVALID_PRICE(address token, int256 answer);

    /// @notice what `amount` of tokenIn is worth in tokenOut. reverts if either token has no usable price
    function convert(address tokenIn, address tokenOut, uint256 amount) external view returns (uint256);

    /// @notice gives `token` a feed if it has none. a feed that's already set stays as it is and false is returned
    function addMissingFeed(address token, address aggregator, uint32 maxAge) external returns (bool added);
}
