// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

struct Winfall {
    address pool;
    string name;
    /// price of one ticket, in paymentToken
    uint256 ticketPrice;
    /// what tickets are priced in (e.g. usdt), address(0) = native. if it differs from currency, the pot is owed
    /// the pot's share of every ticket in currency at the manager's price oracle (chainlink), and buyers pay
    /// with buyTicketsWith
    address paymentToken;
    /// what the pot holds and winners are paid in, address(0) = native
    address currency;
    /// protocol fee: cut of every ticket that doesn't go into the pot, in basis points (10_000 = 100%)
    uint16 feeBps;
    /// what a buyer's referrer gets on the buyer's first referred purchase, in basis points of the ticket price like
    /// feeBps (a buyer pays a referral only once, over all pools). it's taken out of the protocol fee, so it can't
    /// be more than feeBps and the pot is the same with or without a referral. the rest of the fee, or all of it
    /// when no referral is paid, goes to the fee treasury
    uint16 referralBps;
    /// tickets are sold until then
    uint256 closeTime;
    /// winningShares[i] is the cut of the pot prize position i wins, in bps. they have to add up to 10_000
    uint256[] winningShares;
    /// difficultiesBps[i] is the chance that position i has no winner, in bps (0 = always won, at most 9_000). its share then
    /// stays in the pool until it's rolled over into another pool. empty = every position is always won
    uint16[] difficultiesBps;
}

/// @notice how buyTicketsWith pays: up to maxAmountIn of tokenIn, swapped along pancakeswap v3 paths the buyer picks
///         off chain (e.g. with pancakeswap's routing api). a path is packed like the router's exactInput path, in
///         the direction of the swap: tokenIn | fee | token | ... | fee | tokenOut, starting with the wrapped native
///         token (wbnb) when paying native. a path only changes what the purchase costs the buyer, never what the
///         pot or the fee get
struct Payment {
    /// what the buyer pays with, address(0) = native (send maxAmountIn as msg.value)
    address tokenIn;
    /// the most tokenIn the buyer spends (quote it off chain and add a margin), whatever isn't needed is refunded
    uint256 maxAmountIn;
    /// the purchase reverts after this timestamp, so a stuck transaction can't fill at a stale price
    uint256 deadline;
    /// tokenIn -> the pot currency: the pot's share in a pool whose pot is in another currency, the whole price in
    /// a pool whose pot is in its paymentToken. ignored (pass it empty) when tokenIn already is the pot currency,
    /// or is native and the pot currency is the wrapped native token
    bytes potPath;
    /// tokenIn -> paymentToken, for the protocol fee of a pool whose pot is in another currency. ignored (pass it
    /// empty) when tokenIn is the paymentToken, and in pools whose pot is in their paymentToken
    bytes feePath;
}

interface IPoolManager {
    function winfalls(address _winfal) external view returns (Winfall memory);
    function buyTickets(address pool, uint256[] calldata ticketIds, address referrer) external payable;
    function buyTicketsFor(address pool, uint256[] calldata ticketIds, address to, address referrer) external payable;
    function buyTicketsWith(address pool, uint256[] calldata ticketIds, Payment calldata payment, address referrer)
        external
        payable;
    function claimReferral(address token) external returns (uint256 amount);
    function rollover(address fromPool, address toPool) external returns (uint256 amount);
}
