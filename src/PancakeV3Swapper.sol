// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ISwapper} from "./interface/ISwapper.sol";
import {IV3SwapRouter} from "./interface/IV3SwapRouter.sol";

error ZERO_ADDRESS();
error WRONG_NATIVE_AMOUNT(uint256 expected, uint256 sent);
error ONLY_WRAPPED_NATIVE();
error NATIVE_REFUND_FAILED();

interface IWrappedNative {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @notice exact output swaps on pancakeswap v3 for PoolManager, along paths the buyer picks off chain (e.g. with
///         pancakeswap's routing api). nothing is routed or priced on chain: the buyer pays and limits what a swap
///         costs with maxAmountIn, and what's bought is checked at the recipient, so a path, even one through a
///         pool someone planted, can only make the buyer's own purchase cost more or revert.
/// @dev the router only swaps in pools of its own factory (it derives their addresses), so a path can't point at a
///      fake pool. holds no funds between calls: it pulls from the caller, swaps and sends the output straight to
///      the recipient
contract PancakeV3Swapper is ISwapper, ReentrancyGuard {
    IV3SwapRouter public immutable ROUTER;
    /// wbnb on bnb chain, native payments are wrapped into it before swapping
    address public immutable WRAPPED_NATIVE;

    /// @param router pancakeswap v3 SmartRouter
    constructor(address router, address wrappedNative) {
        require(router != address(0) && wrappedNative != address(0), ZERO_ADDRESS());
        ROUTER = IV3SwapRouter(router);
        WRAPPED_NATIVE = wrappedNative;
    }

    /// @dev the input side is the caller's money and maxAmountIn their limit, so a pushed price only costs them more
    function swapExactOut(
        address tokenIn,
        address tokenOut,
        uint256 amountOut,
        uint256 maxAmountIn,
        bytes calldata path,
        address recipient,
        address refundTo
    ) external payable nonReentrant returns (uint256 amountIn) {
        bool native = tokenIn == address(0);
        IERC20 input = IERC20(native ? WRAPPED_NATIVE : tokenIn);
        if (address(input) != tokenOut) {
            _checkPath(path, address(input), tokenOut);
        }

        if (native) {
            require(msg.value == maxAmountIn, WRONG_NATIVE_AMOUNT(maxAmountIn, msg.value));
            IWrappedNative(WRAPPED_NATIVE).deposit{value: msg.value}();
        } else {
            require(msg.value == 0, WRONG_NATIVE_AMOUNT(0, msg.value));
            SafeERC20.safeTransferFrom(input, msg.sender, address(this), maxAmountIn);
        }

        uint256 before = IERC20(tokenOut).balanceOf(recipient);
        if (address(input) == tokenOut) {
            // native paid into its wrapped token: nothing to swap
            require(amountOut <= maxAmountIn, SWAP_INPUT_TOO_HIGH(maxAmountIn, amountOut));
            amountIn = amountOut;
            SafeERC20.safeTransfer(input, recipient, amountOut);
        } else {
            SafeERC20.forceApprove(input, address(ROUTER), maxAmountIn);
            amountIn = ROUTER.exactOutput(
                IV3SwapRouter.ExactOutputParams({
                    path: _reverse(path), recipient: recipient, amountOut: amountOut, amountInMaximum: maxAmountIn
                })
            );
            SafeERC20.forceApprove(input, address(ROUTER), 0);
        }
        uint256 received = IERC20(tokenOut).balanceOf(recipient) - before;
        require(received >= amountOut, SWAP_OUTPUT_TOO_LOW(amountOut, received));

        uint256 refund = maxAmountIn - amountIn;
        if (refund > 0) {
            if (native) {
                IWrappedNative(WRAPPED_NATIVE).withdraw(refund);
                (bool ok,) = payable(refundTo).call{value: refund}("");
                require(ok, NATIVE_REFUND_FAILED());
            } else {
                SafeERC20.safeTransfer(input, refundTo, refund);
            }
        }
        emit SwappedExactOut(recipient, path, amountIn, received, refund);
    }

    /// @dev only for unwrapping refunds
    receive() external payable {
        require(msg.sender == WRAPPED_NATIVE, ONLY_WRAPPED_NATIVE());
    }

    /// @dev a path has to run from what's paid with to what's bought: tokenIn | fee | token | ... | fee | tokenOut
    function _checkPath(bytes calldata path, address tokenIn, address tokenOut) private pure {
        require(path.length >= 43 && (path.length - 20) % 23 == 0, INVALID_PATH());
        require(
            address(bytes20(path[:20])) == tokenIn && address(bytes20(path[path.length - 20:])) == tokenOut,
            INVALID_PATH()
        );
    }

    /// @dev exact output swaps take the path reversed: tokenOut | fee | ... | tokenIn
    function _reverse(bytes memory path) private pure returns (bytes memory reversed) {
        uint256 hops = (path.length - 20) / 23;
        reversed = new bytes(path.length);
        for (uint256 i = 0; i <= hops; i++) {
            // token i of the path becomes token (hops - i) of the reversed path
            uint256 from = i * 23;
            uint256 to = (hops - i) * 23;
            for (uint256 k = 0; k < 20; k++) {
                reversed[to + k] = path[from + k];
            }
            if (i < hops) {
                // fee between token i and i+1 sits right before token (hops - i) in the reversed path
                for (uint256 k = 0; k < 3; k++) {
                    reversed[to - 3 + k] = path[from + 20 + k];
                }
            }
        }
    }
}
