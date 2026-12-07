// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ICompliance} from "./interface/ICompliance.sol";

/// @notice kyc status of wallets, written by the kyc backend. it checks a wallet's owner off chain and records the
///         result here: Approved wallets can collect prizes, Declined ones failed the check, None clears the wallet
///         (still pending, a decline overturned, an approval withdrawn). only Approved matters for payouts: Declined
///         and None wallets both can't collect, and both keep the full claim window to get approved. an approval can be given an expiry after which it no longer counts, so kyc can be made to be
///         redone
contract Compliance is ICompliance, AccessControl {
    /// the kyc backend: sets and clears statuses
    bytes32 public constant KYC_ROLE = keccak256("KYC_ROLE");

    struct Record {
        Status status;
        /// when the status was set
        uint64 since;
        /// the status stops counting at this time, 0 = never
        uint64 expiresAt;
    }

    mapping(address => Record) private _records;

    event StatusChanged(address indexed wallet, Status status, uint64 expiresAt);

    error INVALID_EXPIRY(uint64 expiresAt);

    constructor(address admin) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    // ---- kyc backend ----

    /// @param expiresAt when the status stops counting, 0 = never. ignored for None
    function setStatus(address wallet, Status status, uint64 expiresAt) external onlyRole(KYC_ROLE) {
        _setStatus(wallet, status, expiresAt);
    }

    /// @notice the same status for many wallets
    function setStatuses(address[] calldata wallets, Status status, uint64 expiresAt) external onlyRole(KYC_ROLE) {
        for (uint256 i = 0; i < wallets.length; i++) {
            _setStatus(wallets[i], status, expiresAt);
        }
    }

    function _setStatus(address wallet, Status status, uint64 expiresAt) internal {
        if (status == Status.None) {
            delete _records[wallet];
            expiresAt = 0;
        } else {
            require(expiresAt == 0 || expiresAt > block.timestamp, INVALID_EXPIRY(expiresAt));
            _records[wallet] = Record({status: status, since: uint64(block.timestamp), expiresAt: expiresAt});
        }
        emit StatusChanged(wallet, status, expiresAt);
    }

    // ---- ICompliance ----

    function isCompliant(address wallet) external view returns (bool) {
        (Status status,) = statusOf(wallet);
        return status == Status.Approved;
    }

    /// @notice the current status, None once it expired
    function statusOf(address wallet) public view returns (Status, uint64) {
        Record storage r = _records[wallet];
        if (r.status == Status.None || (r.expiresAt != 0 && block.timestamp >= r.expiresAt)) {
            return (Status.None, 0);
        }
        return (r.status, r.since);
    }

    /// @notice the stored record, expired or not
    function recordOf(address wallet) external view returns (Record memory) {
        return _records[wallet];
    }
}
