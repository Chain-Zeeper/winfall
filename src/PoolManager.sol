// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ISwapper} from "./interface/ISwapper.sol";
import {IVRFCoordinatorV2Plus} from "@chainlink/contracts/src/v0.8/vrf/dev/interfaces/IVRFCoordinatorV2Plus.sol";
import {Winfall, IPoolManager} from "./interface/IPoolManager.sol";
import {IPool} from "./interface/IPool.sol";
import {ClaimWindows} from "./libraries/ClaimWindows.sol";
import {Pool} from "./Pool.sol";

error INVALID_ROLLOVER_TARGET();
error LENGTH_MISMATCH();
error AIRDROP_LIMIT(uint256 left, uint256 requested);
error ONLY_SEED_WITHDRAWABLE(uint256 seeded, uint256 requested);
error POT_LOCKED();
error WINFALL_STILL_OPEN();
error UNKNOWN_POOL(address pool);
error VRF_CONFIG_MISMATCH();
error INVALID_FEES();
error INVALID_TICKET_PRICE();
error ZERO_ADDRESS();
error POOL_CLOSED();
error ZERO_TICKETS();
error WRONG_PAYMENT(uint256 expected, uint256 sent);
error NATIVE_SWAP_UNSUPPORTED();
error SWAPPER_NOT_SET();
error NO_SWAP_NEEDED();
error USE_BUY_TICKETS();
error USE_BUY_TICKETS_WITH();
error MAX_AMOUNT_IN_EXCEEDED(uint256 maxAmountIn, uint256 needed);
error ONLY_SWAPPER();
error EXPIRED();
error NOTHING_TO_CLAIM();

/// @notice deploys every winfall as a cheap EIP-1167 clone of one Pool implementation and owns all of them.
/// @dev this contract must own the chainlink vrf subscription, it adds each new pool as a consumer.
///      roles: DEFAULT_ADMIN_ROLE grants/revokes roles and does the sensitive actions (implementation, rescue),
///      POOL_CREATOR_ROLE creates and runs pools, any number of accounts can hold it
contract PoolManager is IPoolManager, AccessControl, ReentrancyGuard {
    bytes32 public constant POOL_CREATOR_ROLE = keccak256("POOL_CREATOR_ROLE");

    /// 100% in basis points (1 = 0.01%), feeBps and referralBps are both of the ticket price
    uint16 public constant FEE_DENOMINATOR = 10_000;
    uint16 public constant MAX_PROTOCOL_CUT = 5_000;
    /// receives the protocol fee (feeBps) of every ticket
    address public feeTreasury;

    IVRFCoordinatorV2Plus public immutable VRF_COORDINATOR;
    uint256 public immutable vrfSubscriptionId;

    /// Pool implementation new winfalls are cloned from
    address public poolImplementation;
    address[] public allPools;

    mapping(address => Winfall) private _winfalls;

    /// swaps the pot's share of a ticket into the pot currency when paymentToken != currency
    ISwapper public swapper;
    /// route a cross currency pool's pot amount is priced along (paymentToken -> pot currency), found by the swapper
    /// when the pool is created
    mapping(address => bytes) public swapRoute;

    /// who referred each buyer: set by their first purchase with a referrer, the only one that pays a referral
    mapping(address => address) public referrerOf;
    /// how much of a pool's pot arrived by rollover from other pools, in the pot currency
    mapping(address => uint256) public rolledIn;
    /// how much of a pool's pot came from ticket sales, in the pot currency. what's in the pot beyond rolledIn and
    /// this was seeded, and only seeded money can be airdropped against
    mapping(address => uint256) public soldIntoPot;
    /// unclaimed referral earnings per referrer per token (address(0) = native)
    mapping(address => mapping(address => uint256)) public referralEarnings;

    // ---- compliance ----

    /// new pools pay prizes only to wallets it approves, address(0) = anyone
    address public compliance;
    /// claim window of a pot currency without its own tiers
    uint64 public defaultClaimWindow = 30 days;
    /// claim windows per pot currency, by prize size. copied into every new pool, which enforces them itself
    mapping(address => IPool.ClaimWindow[]) private _currencyClaimWindows;

    event PoolImplementationSet(address indexed implementation);
    event PoolCreated(address indexed pool, string name, uint256 closeTime);
    event PotRolledOver(address indexed fromPool, address indexed toPool, uint256 amount);
    event TicketsAirdropped(address indexed pool, address[] to, uint256[] ticketIds);
    event FeeTreasurySet(address indexed treasury);
    event TicketsBought(
        address indexed pool,
        address indexed buyer,
        uint256[] ticketIds,
        uint256 paid,
        /// the whole protocol fee, referralCut is the part of it that went to the referrer
        uint256 fee,
        address referrer,
        uint256 referralCut
    );
    event ReferrerSet(address indexed buyer, address indexed referrer);
    event ReferralClaimed(address indexed referrer, address indexed token, uint256 amount);
    event SwapperSet(address indexed swapper);
    event PaidWithSwap(address indexed pool, address indexed buyer, address indexed tokenIn, uint256 amountIn);
    event SwapRouteSet(address indexed pool, bytes route);
    event ComplianceSet(address indexed compliance);
    event ClaimWindowsSet(address indexed currency, IPool.ClaimWindow[] tiers);
    event DefaultClaimWindowSet(uint64 window);
    event PrizeForfeited(address indexed pool, uint256 indexed index, uint256 amount);

    constructor(
        address admin,
        address _feeTreasury,
        address _poolImplementation,
        address _vrfCoordinator,
        uint256 _vrfSubscriptionId
    ) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(POOL_CREATOR_ROLE, admin);
        _setFeeTreasury(_feeTreasury);
        VRF_COORDINATOR = IVRFCoordinatorV2Plus(_vrfCoordinator);
        vrfSubscriptionId = _vrfSubscriptionId;
        _setPoolImplementation(_poolImplementation);
    }

    function setFeeTreasury(address treasury) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setFeeTreasury(treasury);
    }

    function _setFeeTreasury(address treasury) internal {
        require(treasury != address(0), ZERO_ADDRESS());
        feeTreasury = treasury;
        emit FeeTreasurySet(treasury);
    }

    /// @notice swapper used for pools whose paymentToken differs from their pot currency.
    ///         pools created before keep their stored route, refresh it with refreshSwapRoute if the new swapper
    ///         routes differently
    function setSwapper(address _swapper) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_swapper != address(0), ZERO_ADDRESS());
        swapper = ISwapper(_swapper);
        emit SwapperSet(_swapper);
    }

    /// @notice asks the swapper for the current best route of `pool` (e.g. after liquidity moved to another fee tier)
    function refreshSwapRoute(address pool) external onlyRole(POOL_CREATOR_ROLE) {
        Winfall storage w = _winfalls[pool];
        require(w.pool != address(0), UNKNOWN_POOL(pool));
        require(w.paymentToken != w.currency, NO_SWAP_NEEDED());
        _setSwapRoute(pool, swapper.findRoute(w.paymentToken, w.currency));
    }

    function _setSwapRoute(address pool, bytes memory route) internal {
        swapRoute[pool] = route;
        emit SwapRouteSet(pool, route);
    }

    /// @notice new pools use `implementation`, pools that already exist keep theirs
    function setPoolImplementation(address implementation) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setPoolImplementation(implementation);
    }

    function _setPoolImplementation(address implementation) internal {
        _checkVrfConfig(implementation);
        poolImplementation = implementation;
        emit PoolImplementationSet(implementation);
    }

    /// @dev vrf config is baked into an implementation, it has to point at the subscription this manager owns.
    function _checkVrfConfig(address implementation) internal view {
        require(
            address(Pool(payable(implementation)).VRF_COORDINATOR()) == address(VRF_COORDINATOR)
                && Pool(payable(implementation)).vrfSubscriptionId() == vrfSubscriptionId,
            VRF_CONFIG_MISMATCH()
        );
    }

    /// @notice clones a new pool, initializes it with this manager as owner and registers it as a vrf consumer
    /// @param w fees / price / shares of the winfall, w.pool is ignored and set to the new clone
    function createPool(string calldata symbol, Winfall calldata w)
        external
        onlyRole(POOL_CREATOR_ROLE)
        returns (address pool)
    {
        require(w.ticketPrice > 0, INVALID_TICKET_PRICE());
        // the referral is paid out of the fee, so it can't be bigger than the fee
        require(w.feeBps <= MAX_PROTOCOL_CUT && w.referralBps <= w.feeBps, INVALID_FEES());
        bytes memory route;
        if (w.paymentToken != w.currency) {
            // swapping only between erc20s, use wrapped tokens (wbnb, weth) for native value
            require(w.paymentToken != address(0) && w.currency != address(0), NATIVE_SWAP_UNSUPPORTED());
            require(address(swapper) != address(0), SWAPPER_NOT_SET());
            // reverts if there's no usable route, so a pool can't be created that nobody could buy into
            route = swapper.findRoute(w.paymentToken, w.currency);
        }

        pool = _deployPool(symbol, w);
        VRF_COORDINATOR.addConsumer(vrfSubscriptionId, pool);

        _winfalls[pool] = w;
        _winfalls[pool].pool = pool;
        allPools.push(pool);
        _setPoolClaimRules(pool, w.currency);
        if (route.length > 0) {
            _setSwapRoute(pool, route);
        }
        emit PoolCreated(pool, w.name, w.closeTime);
    }

    function _deployPool(string calldata symbol, Winfall calldata w) internal returns (address pool) {
        pool = Clones.clone(poolImplementation);
        IPool(pool).initialize(address(this), w.name, symbol, _poolConfig(w));
    }

    function _poolConfig(Winfall calldata w) internal pure returns (IPool.PoolConfig memory) {
        return IPool.PoolConfig({
            totalWinners: w.winningShares.length,
            winnerShares: w.winningShares,
            difficultiesBps: w.difficultiesBps,
            currency: w.currency,
            closeTime: w.closeTime
        });
    }

    // ---- pool owner actions, the manager owns every pool and forwards them by role ----

    function requestWinners(address pool) external onlyRole(POOL_CREATOR_ROLE) returns (uint256 requestId) {
        return _pool(pool).requestWinners();
    }

    /// @notice moves the share of the prize positions nobody won in `fromPool`, and its forfeited and renounced prizes,
    ///         straight into `toPool`'s pot. it can be called again for prizes forfeited or renounced later.
    ///         the money can only go into another pool of this manager with the same pot currency that hasn't been
    ///         drawn yet, never to a wallet
    function rollover(address fromPool, address toPool) external onlyRole(POOL_CREATOR_ROLE) returns (uint256 amount) {
        IPool from = _pool(fromPool);
        require(
            fromPool != toPool && _winfalls[toPool].pool != address(0)
                && _winfalls[toPool].currency == _winfalls[fromPool].currency && !IPool(toPool).drawn(),
            INVALID_ROLLOVER_TARGET()
        );
        amount = from.rollover(toPool);
        rolledIn[toPool] += amount;
        emit PotRolledOver(fromPool, toPool, amount);
    }

    /// @notice second step of handing the vrf subscription to this manager: its current owner first calls
    ///         requestSubscriptionOwnerTransfer(subId, manager) on the coordinator, then the admin calls this.
    ///         the manager has to own the subscription to register pools as consumers
    function acceptVrfSubscription() external onlyRole(DEFAULT_ADMIN_ROLE) {
        VRF_COORDINATOR.acceptSubscriptionOwnerTransfer(vrfSubscriptionId);
    }

    /// @notice offers the vrf subscription to `newOwner` (e.g. a new manager), who then has to accept it
    function transferVrfSubscription(address newOwner) external onlyRole(DEFAULT_ADMIN_ROLE) {
        VRF_COORDINATOR.requestSubscriptionOwnerTransfer(vrfSubscriptionId, newOwner);
    }

    /// @notice frees the pool's slot on the vrf subscription once its draw is done
    function releaseVrfConsumer(address pool) external onlyRole(POOL_CREATOR_ROLE) {
        require(_pool(pool).drawn(), WINFALL_STILL_OPEN());
        VRF_COORDINATOR.removeConsumer(vrfSubscriptionId, pool);
    }

    function setPoolBaseURI(address pool, string calldata newBaseURI) external onlyRole(POOL_CREATOR_ROLE) {
        Pool(payable(address(_pool(pool)))).setBaseURI(newBaseURI);
    }

    /// @notice gives away free tickets of `pool`: ticketIds[i] goes to to[i]. limited by airdropsLeft
    function airdrop(address pool, address[] calldata to, uint256[] calldata ticketIds)
        external
        onlyRole(POOL_CREATOR_ROLE)
    {
        require(to.length == ticketIds.length, LENGTH_MISMATCH());
        uint256 left = airdropsLeft(pool);
        require(to.length <= left, AIRDROP_LIMIT(left, to.length));
        IPool p = IPool(pool);
        for (uint256 i = 0; i < to.length; i++) {
            p.airdrop(to[i], ticketIds[i]);
        }
        emit TicketsAirdropped(pool, to, ticketIds);
    }

    /// @notice how many more tickets of `pool` can be airdropped right now. airdropped tickets can be worth as much
    ///         as the money seeded into the pot, counted at the ticket price: every free ticket is backed by seeded
    ///         money like a bought one is by its price. ticket sales and money rolled over from another pool don't
    ///         add any allowance. a pot in another currency than the tickets is valued at the swapper's twap
    function airdropsLeft(address pool) public view returns (uint256) {
        Winfall storage w = _winfalls[pool];
        require(w.pool != address(0), UNKNOWN_POOL(pool));
        uint256 seeded = seededPot(pool);
        if (seeded > 0 && w.paymentToken != w.currency) {
            seeded = swapper.quote(swapper.findRoute(w.currency, w.paymentToken), seeded);
        }
        uint256 allowed = seeded / w.ticketPrice;
        uint256 airdropped = IPool(pool).ticketsAirdropped();
        return allowed > airdropped ? allowed - airdropped : 0;
    }

    /// @notice the part of `pool`'s pot that was seeded: what's in it beyond ticket sales and rollovers
    function seededPot(address pool) public view returns (uint256) {
        uint256 pot = _pool(pool).pot();
        uint256 notSeeded = rolledIn[pool] + soldIntoPot[pool];
        return pot > notSeeded ? pot - notSeeded : 0;
    }

    /// @notice rescues tokens from a pool. its pot currency only when the pool allows it: leftovers once winners
    ///         are paid and the unwon share rolled over, or the seeded money of a pool that closed without any
    ///         ticket (pass type(uint256).max for all of the seed)
    function rescuePoolFunds(address pool, address token, address to, uint256 amount)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        IPool p = _pool(pool);
        // the pool allows more than this, the limits on its pot currency are enforced here
        if (token == _winfalls[pool].currency) {
            if (p.unsoldAndClosed()) {
                // a pool that closed without any ticket gives its seed back, but not money that rolled over into it
                uint256 seeded = seededPot(pool);
                if (amount == type(uint256).max) {
                    amount = seeded;
                }
                require(amount <= seeded, ONLY_SEED_WITHDRAWABLE(seeded, amount));
            } else {
                // otherwise only leftovers: every winner paid and the unwon share rolled over
                require(p.allClaimed() && p.rolloverAmount() == 0, POT_LOCKED());
            }
        }
        p.rescueFunds(token, to, amount);
    }

    // ---- compliance ----

    /// @notice pools created from now on pay prizes only to wallets `compliance_` approves (address(0) = anyone)
    function setCompliance(address compliance_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        compliance = compliance_;
        emit ComplianceSet(compliance_);
    }

    /// @notice changes who an existing pool pays prizes to, e.g. to move it to a new kyc provider
    function setPoolCompliance(address pool, address compliance_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pool(pool).setCompliance(compliance_);
    }

    /// @notice claim windows for pots in `currency`, by prize size: tiers sorted by minPrize, the first one from 0.
    ///         a prize gets the window of the last tier it reaches. empty = defaultClaimWindow for every prize.
    ///         only pools created afterwards use them
    function setClaimWindows(address currency, IPool.ClaimWindow[] calldata tiers)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (tiers.length > 0) {
            ClaimWindows.validate(tiers);
        }
        delete _currencyClaimWindows[currency];
        for (uint256 i = 0; i < tiers.length; i++) {
            _currencyClaimWindows[currency].push(tiers[i]);
        }
        emit ClaimWindowsSet(currency, tiers);
    }

    function setDefaultClaimWindow(uint64 window) external onlyRole(DEFAULT_ADMIN_ROLE) {
        ClaimWindows.checkWindow(window);
        defaultClaimWindow = window;
        emit DefaultClaimWindowSet(window);
    }

    /// @dev gives a new pool its claim windows and compliance, before any ticket exists
    function _setPoolClaimRules(address pool, address currency) internal {
        IPool.ClaimWindow[] memory tiers = _currencyClaimWindows[currency];
        if (tiers.length == 0) {
            tiers = new IPool.ClaimWindow[](1);
            tiers[0] = IPool.ClaimWindow({minPrize: 0, window: defaultClaimWindow});
        }
        IPool(pool).setClaimWindows(tiers);
        if (compliance != address(0)) {
            IPool(pool).setCompliance(compliance);
        }
    }

    function claimWindows(address currency) external view returns (IPool.ClaimWindow[] memory) {
        return _currencyClaimWindows[currency];
    }

    /// @notice takes winner `index`'s prize away once its claim deadline passed and its holder isn't compliant. the
    ///         pool checks both (see IPool.forfeitable). the money can then only leave through rollover() into
    ///         another pool
    function forfeit(address pool, uint256 index) external onlyRole(POOL_CREATOR_ROLE) returns (uint256 amount) {
        amount = _pool(pool).forfeit(index);
        emit PrizeForfeited(pool, index, amount);
    }

    // ---- tickets ----

    /// @notice buys the tickets numbered `ticketIds` of `pool` for msg.sender at the pool's ticketPrice each, paid in
    ///         the pool's paymentToken. for pools whose pot is in that same token (others: buyTicketsWith).
    ///         the whole batch reverts with TICKET_TAKEN if any id is already bought (check with pool.ticketExists first).
    ///         feeBps of the price is the protocol fee, the rest goes into the pool's pot. out of that fee the buyer's
    ///         referrer gets referralBps of the price (claimable with claimReferral), the fee treasury what's left.
    ///         native pools take exact msg.value, token pools need an approval of the full price.
    /// @param referrer who referred the buyer, address(0) for nobody. a buyer pays a referral once, on their first
    ///        purchase with a referrer. it's ignored on every purchase after that, in any pool
    function buyTickets(address pool, uint256[] calldata ticketIds, address referrer) external payable nonReentrant {
        Winfall storage w = _checkBuy(pool, ticketIds.length);
        // a pot in another currency has to be bought on the market, which needs the buyer's price limit
        require(w.paymentToken == w.currency, USE_BUY_TICKETS_WITH());
        uint256 total = w.ticketPrice * ticketIds.length;

        if (w.paymentToken == address(0)) {
            require(msg.value == total, WRONG_PAYMENT(total, msg.value));
        } else {
            require(msg.value == 0, WRONG_PAYMENT(0, msg.value));
        }
        address paidReferrer = _referrer(referrer);
        _distribute(w, pool, total, msg.sender, paidReferrer);
        _mint(pool, ticketIds, total, w, paidReferrer);
    }

    /// @notice buys tickets paying with `tokenIn` (address(0) = native, with msg.value = maxAmountIn), swapped on the
    ///         buyer's account into exactly what the purchase owes. whatever of maxAmountIn isn't needed is refunded.
    ///         - pot in the pool's paymentToken: tokenIn is swapped into exactly the ticket price.
    ///         - pot in another currency: the pool is owed the pot currency that the pot's part of the price is worth
    ///           at the twap, and the protocol its fee in paymentToken. the buyer's tokenIn buys exactly those two
    ///           amounts (a part that's already in the right token isn't swapped), also when tokenIn is the
    ///           paymentToken itself. the pot gets its full amount whatever the market does during the purchase: a
    ///           pushed price only makes the purchase cost the buyer more, up to maxAmountIn.
    /// @param maxAmountIn the most tokenIn the buyer is willing to spend (quote it off chain and add a margin)
    /// @param deadline the purchase reverts after this timestamp, so a stuck transaction can't fill at a stale price
    /// @param referrer same as in buyTickets
    function buyTicketsWith(
        address pool,
        uint256[] calldata ticketIds,
        address tokenIn,
        uint256 maxAmountIn,
        uint256 deadline,
        address referrer
    ) external payable nonReentrant {
        require(block.timestamp <= deadline, EXPIRED());
        Winfall storage w = _checkBuy(pool, ticketIds.length);
        require(w.paymentToken != address(0), NATIVE_SWAP_UNSUPPORTED());
        require(address(swapper) != address(0), SWAPPER_NOT_SET());
        uint256 total = w.ticketPrice * ticketIds.length;
        address paidReferrer = _referrer(referrer);

        emit PaidWithSwap(pool, msg.sender, tokenIn, _payWith(w, pool, total, tokenIn, maxAmountIn, paidReferrer));
        _mint(pool, ticketIds, total, w, paidReferrer);
    }

    /// @dev takes the buyer's whole limit of tokenIn, delivers what the purchase owes out of it and gives the rest
    ///      back. returns what was spent
    function _payWith(
        Winfall storage w,
        address pool,
        uint256 total,
        address tokenIn,
        uint256 maxAmountIn,
        address referrer
    ) internal returns (uint256) {
        if (tokenIn == address(0)) {
            require(msg.value == maxAmountIn, WRONG_PAYMENT(maxAmountIn, msg.value));
        } else {
            require(msg.value == 0, WRONG_PAYMENT(0, msg.value));
            SafeERC20.safeTransferFrom(IERC20(tokenIn), msg.sender, address(this), maxAmountIn);
        }

        uint256 left = maxAmountIn;
        address payToken = w.paymentToken;
        if (payToken == w.currency) {
            require(tokenIn != payToken, USE_BUY_TICKETS());
            left -= _deliver(tokenIn, payToken, total, left, address(this));
            _distribute(w, pool, total, address(this), referrer);
        } else {
            uint256 fee = total * w.feeBps / FEE_DENOMINATOR;
            // what the pot's part of the price is worth in the pot currency, at a price the buyer can't move
            uint256 potAmount = swapper.quote(swapRoute[pool], total - fee);
            left -= _deliver(tokenIn, w.currency, potAmount, left, pool);
            left -= _deliver(tokenIn, payToken, fee, left, address(this));
            soldIntoPot[pool] += potAmount;
            _payFee(w, total, fee, referrer);
        }

        if (left > 0) {
            if (tokenIn == address(0)) {
                _sendEth(msg.sender, left);
            } else {
                SafeERC20.safeTransfer(IERC20(tokenIn), msg.sender, left);
            }
        }
        return maxAmountIn - left;
    }

    /// @dev gets exactly `amountOut` of `tokenOut` to `recipient`, paid out of `budget` of `tokenIn` held by this
    ///      contract. no swap if it's the same token. returns what it cost, unspent input comes back here
    function _deliver(address tokenIn, address tokenOut, uint256 amountOut, uint256 budget, address recipient)
        internal
        returns (uint256 cost)
    {
        if (amountOut == 0) return 0;
        if (tokenIn == tokenOut) {
            require(amountOut <= budget, MAX_AMOUNT_IN_EXCEEDED(budget, amountOut));
            if (recipient != address(this)) {
                SafeERC20.safeTransfer(IERC20(tokenOut), recipient, amountOut);
            }
            return amountOut;
        }
        if (tokenIn == address(0)) {
            return
                swapper.swapExactOut{value: budget}(address(0), tokenOut, amountOut, budget, recipient, address(this));
        }
        SafeERC20.forceApprove(IERC20(tokenIn), address(swapper), budget);
        cost = swapper.swapExactOut(tokenIn, tokenOut, amountOut, budget, recipient, address(this));
        SafeERC20.forceApprove(IERC20(tokenIn), address(swapper), 0);
    }

    /// @dev native refunds of unspent input from the swapper
    receive() external payable {
        require(msg.sender == address(swapper), ONLY_SWAPPER());
    }

    function _checkBuy(address pool, uint256 count) internal view returns (Winfall storage w) {
        w = _winfalls[pool];
        require(w.pool != address(0), UNKNOWN_POOL(pool));
        require(IPool(pool).isOpen(), POOL_CLOSED());
        require(count > 0, ZERO_TICKETS());
    }

    /// @notice sends msg.sender their referral earnings in `token` (address(0) = native)
    function claimReferral(address token) external nonReentrant returns (uint256 amount) {
        amount = referralEarnings[msg.sender][token];
        require(amount > 0, NOTHING_TO_CLAIM());
        referralEarnings[msg.sender][token] = 0;
        if (token == address(0)) {
            _sendEth(msg.sender, amount);
        } else {
            SafeERC20.safeTransfer(IERC20(token), msg.sender, amount);
        }
        emit ReferralClaimed(msg.sender, token, amount);
    }

    /// @dev the referrer this purchase pays, if any. a buyer pays a referral once: on their first purchase made with
    ///      a referrer (not themselves). that referrer stays on record in referrerOf, and no later purchase of the
    ///      buyer, in any pool, pays a referral again
    function _referrer(address referrer) internal returns (address) {
        if (referrerOf[msg.sender] != address(0)) return address(0);
        if (referrer == address(0) || referrer == msg.sender) return address(0);
        referrerOf[msg.sender] = referrer;
        emit ReferrerSet(msg.sender, referrer);
        return referrer;
    }

    /// @dev same currency pools: splits `total` paymentToken into the protocol fee and the pot. `from` is the buyer
    ///      (pull with an approval) or this contract (already holds it after a swap). native payments already
    ///      arrived as msg.value
    function _distribute(Winfall storage w, address pool, uint256 total, address from, address referrer) internal {
        uint256 fee = total * w.feeBps / FEE_DENOMINATOR;
        uint256 toPot = total - fee;
        address payToken = w.paymentToken;
        if (payToken == address(0)) {
            _sendEth(pool, toPot);
        } else {
            _move(IERC20(payToken), from, pool, toPot);
            _move(IERC20(payToken), from, address(this), fee);
        }
        soldIntoPot[pool] += toPot;
        _payFee(w, total, fee, referrer);
    }

    /// @dev splits the protocol fee, held by this contract in paymentToken, into the referrer's cut and the
    ///      treasury's. the referral is a share of the ticket price like the fee, but taken out of the fee, never
    ///      out of the pot. it stays here as claimable earnings, so a referrer that can't receive can't block
    ///      purchases
    function _payFee(Winfall storage w, uint256 total, uint256 fee, address referrer) internal {
        uint256 referralCut = referrer == address(0) ? 0 : total * w.referralBps / FEE_DENOMINATOR;
        address payToken = w.paymentToken;
        if (referralCut > 0) {
            referralEarnings[referrer][payToken] += referralCut;
        }
        if (payToken == address(0)) {
            _sendEth(feeTreasury, fee - referralCut);
        } else {
            _move(IERC20(payToken), address(this), feeTreasury, fee - referralCut);
        }
    }

    function _move(IERC20 token, address from, address to, uint256 amount) internal {
        if (amount == 0 || from == to) return;
        if (from == address(this)) {
            SafeERC20.safeTransfer(token, to, amount);
        } else {
            SafeERC20.safeTransferFrom(token, from, to, amount);
        }
    }

    /// @param referrer the referrer this purchase paid, address(0) if none
    function _mint(address pool, uint256[] calldata ticketIds, uint256 total, Winfall storage w, address referrer)
        internal
    {
        for (uint256 i = 0; i < ticketIds.length; i++) {
            IPool(pool).safeMint(msg.sender, ticketIds[i]);
        }
        uint256 fee = total * w.feeBps / FEE_DENOMINATOR;
        emit TicketsBought(
            pool,
            msg.sender,
            ticketIds,
            total,
            fee,
            referrer,
            referrer == address(0) ? 0 : total * w.referralBps / FEE_DENOMINATOR
        );
    }

    function _sendEth(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok,) = payable(to).call{value: amount}("");
        require(ok, "eth transfer failed");
    }

    // ---- views ----

    function winfalls(address pool) external view returns (Winfall memory) {
        return _winfalls[pool];
    }

    function totalPools() external view returns (uint256) {
        return allPools.length;
    }

    /// @notice the pool's prize pot: its live balance while it fills up, the snapshot once payouts started
    function getPrizePool(address pool) external view returns (uint256) {
        return _pool(pool).pot();
    }

    function _pool(address pool) internal view returns (IPool) {
        require(_winfalls[pool].pool != address(0), UNKNOWN_POOL(pool));
        return IPool(pool);
    }

    // TODO airdrop: cant mint more than 10 % of ticket price of pool
}
