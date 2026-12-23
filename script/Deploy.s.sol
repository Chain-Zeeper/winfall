// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import {Script, console} from "forge-std/Script.sol";
import {IVRFCoordinatorV2Plus} from "@chainlink/contracts/src/v0.8/vrf/dev/interfaces/IVRFCoordinatorV2Plus.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Pool} from "../src/Pool.sol";
import {PoolManager} from "../src/PoolManager.sol";
import {PancakeV3Swapper} from "../src/PancakeV3Swapper.sol";
import {ChainlinkPriceOracle} from "../src/ChainlinkPriceOracle.sol";
import {Compliance} from "../src/Compliance.sol";
import {NetworkConfig} from "./NetworkConfig.sol";

interface ILinkToken {
    function balanceOf(address owner) external view returns (uint256);
    function transferAndCall(address to, uint256 value, bytes calldata data) external returns (bool);
}

interface IVRFCoordinatorInfo {
    function LINK() external view returns (address);
    function LINK_NATIVE_FEED() external view returns (address);
    function s_provingKeys(bytes32 keyHash) external view returns (bool exists, uint64 maxGas);
    function s_config()
        external
        view
        returns (
            uint16 minimumRequestConfirmations,
            uint32 maxGasLimit,
            bool reentrancyLock,
            uint32 stalenessSeconds,
            uint32 gasAfterPaymentCalculation,
            uint32 fulfillmentFlatFeeNativePPM,
            uint32 fulfillmentFlatFeeLinkDiscountPPM,
            uint8 nativePremiumPercentage,
            uint8 linkPremiumPercentage
        );
}

/// @notice deploys Pool (implementation), PancakeV3Swapper, ChainlinkPriceOracle (with the price feeds of
///         NetworkConfig), Compliance and PoolManager, and hands the vrf subscription to the manager. kyc is on from
///         the start: every pool pays prizes only to wallets approved in Compliance. an admin can turn it off for new
///         pools with PoolManager.setCompliance(address(0)).
///
///         forge script script/Deploy.s.sol --rpc-url bsc_testnet --broadcast --account <keystore>
///
///         env:
///           VRF_SUBSCRIPTION_ID  required. a subscription the deployer owns, create it with
///                                script/CreateVrfSubscription.s.sol or at vrf.chain.link
///           ADMIN                optional, default: the deployer. gets both PoolManager roles, owns the price
///                                oracle and is admin of Compliance
///           KYC_BACKEND          optional, default: ADMIN. the wallet that approves winners (KYC_ROLE on Compliance)
///           FEE_TREASURY         optional, default: the deployer
///           VRF_FUND_LINK        optional, LINK (in wei) to fund the subscription with from the deployer
///           VRF_MIN_LINK         optional, LINK (in wei) the subscription has to hold for a draw to be requested.
///                                default: twice what one draw can cost at most on the key hash's gas lane
///           network overrides    see NetworkConfig.sol
contract Deploy is Script, NetworkConfig {
    function run()
        external
        returns (
            PoolManager manager,
            Pool poolImplementation,
            PancakeV3Swapper swapper,
            ChainlinkPriceOracle oracle,
            Compliance compliance
        )
    {
        Network memory net = _network();
        uint256 subId = vm.envUint("VRF_SUBSCRIPTION_ID");
        IVRFCoordinatorV2Plus coordinator = IVRFCoordinatorV2Plus(net.vrfCoordinator);

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        address admin = vm.envOr("ADMIN", deployer);
        address treasury = vm.envOr("FEE_TREASURY", deployer);
        address kycBackend = vm.envOr("KYC_BACKEND", admin);

        // fail before sending anything if the hand over of the subscription can't work
        (,,, address subOwner,) = coordinator.getSubscription(subId);
        require(subOwner == deployer, "deployer doesn't own VRF_SUBSCRIPTION_ID");

        poolImplementation = new Pool(net.vrfCoordinator, net.vrfKeyHash, subId);
        swapper = new PancakeV3Swapper(net.smartRouter, net.wrappedNative);
        // the deployer is admin of the manager and owner of the oracle for the setup below, both move to ADMIN at
        // the end
        oracle = new ChainlinkPriceOracle(deployer);
        for (uint256 i = 0; i < net.priceFeeds.length; i++) {
            oracle.setFeed(net.priceFeeds[i].token, net.priceFeeds[i].feed, net.priceFeeds[i].maxAge);
        }
        manager = new PoolManager(deployer, treasury, address(poolImplementation), net.vrfCoordinator, subId);
        manager.setSwapper(address(swapper));
        manager.setPriceOracle(address(oracle));
        // lets the manager's admin add a missing feed while creating a pool (createPool)
        oracle.setFeedAdder(address(manager));
        compliance = new Compliance(deployer);
        compliance.grantRole(compliance.KYC_ROLE(), kycBackend);
        manager.setCompliance(address(compliance));

        // the manager has to own the subscription to add pools as consumers when they're drawn
        coordinator.requestSubscriptionOwnerTransfer(subId, address(manager));
        manager.acceptVrfSubscription();
        manager.setMinVrfBalance(_minLink(net));

        uint256 fundLink = vm.envOr("VRF_FUND_LINK", uint256(0));
        if (fundLink > 0) {
            ILinkToken link = ILinkToken(IVRFCoordinatorInfo(net.vrfCoordinator).LINK());
            link.transferAndCall(net.vrfCoordinator, fundLink, abi.encode(subId));
        }

        if (admin != deployer) {
            manager.grantRole(manager.DEFAULT_ADMIN_ROLE(), admin);
            manager.grantRole(manager.POOL_CREATOR_ROLE(), admin);
            manager.renounceRole(manager.POOL_CREATOR_ROLE(), deployer);
            manager.renounceRole(manager.DEFAULT_ADMIN_ROLE(), deployer);
            oracle.transferOwnership(admin);
            compliance.grantRole(compliance.DEFAULT_ADMIN_ROLE(), admin);
            compliance.renounceRole(compliance.DEFAULT_ADMIN_ROLE(), deployer);
        }
        vm.stopBroadcast();

        console.log("chain id            ", block.chainid);
        console.log("PoolManager         ", address(manager));
        console.log("Pool implementation ", address(poolImplementation));
        console.log("PancakeV3Swapper    ", address(swapper));
        console.log("ChainlinkPriceOracle", address(oracle));
        console.log("tokens with a feed  ", net.priceFeeds.length);
        console.log("KYC                  ON, Compliance", address(compliance));
        console.log("kyc backend         ", kycBackend);
        console.log("admin               ", admin);
        console.log("fee treasury        ", treasury);
        console.log("vrf subscription    ", subId);
        console.log("min LINK for a draw ", manager.minVrfBalance(), "(in wei)");
        if (fundLink == 0) {
            console.log(
                "no LINK added: fund the subscription (not the PoolManager) at vrf.chain.link before the first draw"
            );
        }
    }

    /// @dev VRF_MIN_LINK, by default twice what one draw costs at most: the callback and the coordinator's own work at the lane's highest gas
    ///      price, plus chainlink's premium, at the current LINK price
    function _minLink(Network memory net) internal view returns (uint96) {
        uint256 given = vm.envOr("VRF_MIN_LINK", uint256(0));
        if (given > 0) return SafeCast.toUint96(given);
        IVRFCoordinatorInfo info = IVRFCoordinatorInfo(net.vrfCoordinator);
        (bool exists, uint64 maxGasPrice) = info.s_provingKeys(net.vrfKeyHash);
        require(exists, "VRF_KEY_HASH isn't a key hash of this coordinator");
        (,,,, uint32 gasAfterPayment,,,, uint8 premium) = info.s_config();
        (, int256 weiPerLink,,,) = AggregatorV3Interface(info.LINK_NATIVE_FEED()).latestRoundData();
        require(weiPerLink > 0, "no LINK price, set VRF_MIN_LINK");
        uint256 gas = 100_000 + 120_000 + gasAfterPayment; // callback limit, proof verification, payment
        return SafeCast.toUint96(2 * gas * maxGasPrice * (100 + premium) / 100 * 1e18 / uint256(weiPerLink));
    }
}
