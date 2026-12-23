// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

/// @notice what PoolManager needs to turn a buyer's payment into the tokens a purchase owes. implementations own the
///         dex specifics, so the manager can move to another dex by pointing at a new swapper. no pricing happens
///         here: what a pot is owed comes from the manager's price oracle, never from the dex
interface ISwapper {
    error INVALID_PATH();
    error SWAP_OUTPUT_TOO_LOW(uint256 minOut, uint256 received);
    error SWAP_INPUT_TOO_HIGH(uint256 maxAmountIn, uint256 needed);

    event SwappedExactOut(address indexed recipient, bytes path, uint256 amountIn, uint256 amountOut, uint256 refunded);

    /// @notice buys exactly amountOut of tokenOut for `recipient` spending at most maxAmountIn of tokenIn, along
    ///         `path` (tokenIn | fee | token | ... | fee | tokenOut, starting with the wrapped native token when
    ///         paying native). tokenIn = address(0) means native: send maxAmountIn as msg.value. otherwise pulls
    ///         maxAmountIn from msg.sender (needs an approval). the unspent input goes back to `refundTo`.
    ///         the caller's own maxAmountIn is the limit on what it costs, the path only changes how much of it is
    ///         spent. `path` is ignored when nothing has to be swapped (native into the wrapped native token)
    function swapExactOut(
        address tokenIn,
        address tokenOut,
        uint256 amountOut,
        uint256 maxAmountIn,
        bytes calldata path,
        address recipient,
        address refundTo
    ) external payable returns (uint256 amountIn);
}
