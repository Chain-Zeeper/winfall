// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import {Script} from "forge-std/Script.sol";

/// @notice per chain addresses the scripts need. every address can be overridden with an env var of the same name
///         in upper snake case (VRF_COORDINATOR, VRF_KEY_HASH, SMART_ROUTER, WRAPPED_NATIVE)
abstract contract NetworkConfig is Script {
    /// a token the price oracle prices, with its chainlink usd feed
    struct PriceFeed {
        address token;
        /// the feed's proxy address from chainlink's docs, quoted in usd
        address feed;
        /// seconds after which its price counts as stale: the feed's heartbeat plus a margin
        uint32 maxAge;
    }

    struct Network {
        /// chainlink vrf v2.5 coordinator and the key hash (gas lane) requests use
        address vrfCoordinator;
        bytes32 vrfKeyHash;
        /// pancakeswap v3
        address smartRouter;
        address wrappedNative;
        /// tokens that can be the payment token or pot currency of a pool whose pot is in another currency
        PriceFeed[] priceFeeds;
    }

    uint256 internal constant BSC_TESTNET = 97;
    uint256 internal constant BSC_MAINNET = 56;

    function _network() internal view returns (Network memory net) {
        if (block.chainid == BSC_TESTNET) {
            // checked on chain: coordinator.LINK() is testnet LINK and the key hash is a registered proving key
            // (50 gwei lane), SmartRouter.WETH9() is the WBNB below
            net.vrfCoordinator = 0xDA3b641D438362C440Ac5458c57e00a712b66700;
            net.vrfKeyHash = 0x8596b430971ac45bdf6088665b9ad8e8630c9d5049ab54b14dff711bee7c0e26;
            net.smartRouter = 0x9a489505a00cE272eAa5e07Dba6491314CaE3796;
            net.wrappedNative = 0xae13d989daC2f0dEbFf460aC112a837C89BAa7cd;
        } else if (block.chainid == BSC_MAINNET) {
            // pancakeswap addresses are the ones the fork tests run against. the vrf coordinator and key hash have to
            // be given: take them from chainlink's docs for bnb chain and check them on chain first
            net.smartRouter = 0x13f4EA83D0bd40E75C8222255bc855a974568Dd4;
            net.wrappedNative = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
        } else {
            revert("unsupported chain: add it to NetworkConfig");
        }

        net.vrfCoordinator = vm.envOr("VRF_COORDINATOR", net.vrfCoordinator);
        net.vrfKeyHash = vm.envOr("VRF_KEY_HASH", net.vrfKeyHash);
        net.smartRouter = vm.envOr("SMART_ROUTER", net.smartRouter);
        net.wrappedNative = vm.envOr("WRAPPED_NATIVE", net.wrappedNative);
        net.priceFeeds = _priceFeeds();
        require(
            net.vrfCoordinator != address(0) && net.vrfKeyHash != bytes32(0), "set VRF_COORDINATOR and VRF_KEY_HASH"
        );
    }

    /// @notice the chainlink usd feeds known for this chain: Deploy.s.sol sets all of them, CreatePool.s.sol sets the
    ///         one a new pool needs when the oracle doesn't price its token yet. add a token here to have both pick it
    ///         up; its feed's proxy address is in chainlink's docs for bnb chain (check description() on chain)
    function _priceFeeds() internal view returns (PriceFeed[] memory feeds) {
        if (block.chainid == BSC_TESTNET) {
            // checked on chain: description() "USDT / USD", 8 decimals, updated about once a day. testnet also has
            // BTC / USD and ETH / USD feeds, add them here for the test tokens you use as pots
            feeds = new PriceFeed[](1);
            feeds[0] = PriceFeed(
                0x337610d27c682E347C9cD60BD4b3b107C9d34dDd, 0xEca2605f0BCF2BA5966372C99837b1F182d3D620, 25 hours
            ); // testnet USDT, USDT / USD
        } else if (block.chainid == BSC_MAINNET) {
            // checked on chain: description() of each feed, 8 decimals. BTC, ETH and BNB update about every 30 to 60
            // seconds, USDT about every 15 minutes
            feeds = new PriceFeed[](4);
            feeds[0] = PriceFeed(
                0x55d398326f99059fF775485246999027B3197955, 0xB97Ad0E74fa7d920791E90258A6E2085088b4320, 1 hours
            ); // USDT, USDT / USD
            feeds[1] = PriceFeed(
                0x7130d2A12B9BCbFAe4f2634d864A1Ee1Ce3Ead9c, 0x264990fbd0A4796A3E3d8E37C4d5F87a3aCa5Ebf, 10 minutes
            ); // BTCB, BTC / USD
            feeds[2] = PriceFeed(
                0x2170Ed0880ac9A755fd29B2688956BD959F933F8, 0x9ef1B8c0E4F7dc8bF5719Ea496883DC6401d5b2e, 10 minutes
            ); // ETH, ETH / USD
            feeds[3] = PriceFeed(
                0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c, 0x0567F2323251f0Aab15c8dFb1967E4e8A7D42aeE, 10 minutes
            ); // WBNB, BNB / USD
        } else {
            revert("unsupported chain: add it to NetworkConfig");
        }
    }
}
