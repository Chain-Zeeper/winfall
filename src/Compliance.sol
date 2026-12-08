// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ICompliance} from "./interface/ICompliance.sol";

/// @notice kyc status of wallets, written by the kyc backend. it checks a wallet's owner off chain and records the
///         result here: Approved wallets can collect prizes, Declined ones failed the check, None clears the wallet
///         (still pending, a decline overturned, an approval withdrawn). only Approved matters for payouts: Declined
///         and None wallets both can't collect, and both keep the full claim window to get approved. a status never
///         expires, it only changes when the backend sets a new one
contract Compliance is ICompliance, AccessControl {
    /// the kyc backend: sets and clears statuses
    bytes32 public constant KYC_ROLE = keccak256("KYC_ROLE");

    struct Record {
        Status status;
        /// when the status was set
        uint64 since;
    }

    mapping(address => Record) private _records;

    event StatusChanged(address indexed wallet, Status status);

    error ZERO_ADMIN();

    constructor(address admin) {
        require(admin != address(0), ZERO_ADMIN());
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    // ---- kyc backend ----

    function setStatus(address wallet, Status status) external onlyRole(KYC_ROLE) {
        _setStatus(wallet, status);
    }

    /// @notice the same status for many wallets
    function setStatuses(address[] calldata wallets, Status status) external onlyRole(KYC_ROLE) {
        for (uint256 i = 0; i < wallets.length; i++) {
            _setStatus(wallets[i], status);
        }
    }

    function _setStatus(address wallet, Status status) internal {
        if (status == Status.None) {
            delete _records[wallet];
        } else {
            _records[wallet] = Record({status: status, since: uint64(block.timestamp)});
        }
        emit StatusChanged(wallet, status);
    }

    // ---- ICompliance ----

    function isCompliant(address wallet) external view returns (bool) {
        return _records[wallet].status == Status.Approved;
    }

    /// @notice the current status and when it was set (0 for None)
    function statusOf(address wallet) external view returns (Status, uint64) {
        Record storage r = _records[wallet];
        return (r.status, r.since);
    }
}
