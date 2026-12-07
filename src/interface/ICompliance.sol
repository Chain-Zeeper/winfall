// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

/// @notice who may receive prizes. pools ask it before paying a winner
interface ICompliance {
    enum Status {
        /// never checked, or the last result was revoked or expired
        None,
        Approved,
        /// the kyc check failed. the wallet can't collect prizes, but like an unchecked one it keeps its claim window:
        /// an unclaimed prize can only be forfeited once that ran out
        Declined
    }

    /// @notice `wallet` passed kyc and that result hasn't expired or been revoked
    function isCompliant(address wallet) external view returns (bool);
    /// @notice `wallet`'s current kyc result and when it was attested (0 for None)
    function statusOf(address wallet) external view returns (Status status, uint64 since);
}
