// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import {IPool} from "../interface/IPool.sol";

/// @notice claim windows by prize size: tiers sorted by minPrize, the first one from 0. a prize gets the window of the
///         last tier it reaches
library ClaimWindows {
    /// the minimum protects winners, the maximum makes sure a prize nobody can collect isn't locked for years
    uint64 internal constant MIN_WINDOW = 1 days;
    uint64 internal constant MAX_WINDOW = 365 days;

    error INVALID_CLAIM_WINDOWS();

    function validate(IPool.ClaimWindow[] memory tiers) internal pure {
        require(tiers.length > 0 && tiers[0].minPrize == 0, INVALID_CLAIM_WINDOWS());
        for (uint256 i = 0; i < tiers.length; i++) {
            checkWindow(tiers[i].window);
            require(i == 0 || tiers[i].minPrize > tiers[i - 1].minPrize, INVALID_CLAIM_WINDOWS());
        }
    }

    function checkWindow(uint64 window) internal pure {
        require(window >= MIN_WINDOW && window <= MAX_WINDOW, INVALID_CLAIM_WINDOWS());
    }

    function windowOf(IPool.ClaimWindow[] storage tiers, uint256 prize) internal view returns (uint64 window) {
        for (uint256 i = 0; i < tiers.length && tiers[i].minPrize <= prize; i++) {
            window = tiers[i].window;
        }
    }
}
