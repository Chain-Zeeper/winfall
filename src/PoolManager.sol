// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ISwapper} from "./interface/ISwapper.sol";
import {IPriceOracle, FeedConfig} from "./interface/IPriceOracle.sol";
import {IVRFCoordinatorV2Plus} from "@chainlink/contracts/src/v0.8/vrf/dev/interfaces/IVRFCoordinatorV2Plus.sol";
import {Winfall, Payment, IPoolManager} from "./interface/IPoolManager.sol";
import {IPool, IPoolOwner} from "./interface/IPool.sol";
import {ClaimWindows} from "./libraries/ClaimWindows.sol";
import {Pool} from "./Pool.sol";

error INVALID_ROLLOVER_TARGET();
error ROLLOVER_TARGET_CLOSES_TOO_SOON(uint256 closeTime, uint256 earliestCloseTime);
error LENGTH_MISMATCH();
error AIRDROP_LIMIT(uint256 left, uint256 requested);
error ONLY_SEED_WITHDRAWABLE(uint256 seeded, uint256 requested);
error POT_LOCKED();
error WINFALL_STILL_OPEN();
error UNKNOWN_POOL(address pool);
error VRF_CONFIG_MISMATCH();
error VRF_BALANCE_TOO_LOW(uint256 balance, uint256 min);
error INVALID_FEES();
error INVALID_TICKET_PRICE();
error ZERO_ADDRESS();
error POOL_CLOSED();
error ZERO_TICKETS();
error WRONG_PAYMENT(uint256 expected, uint256 sent);
error NATIVE_SWAP_UNSUPPORTED();
error SWAPPER_NOT_SET();
error PRICE_ORACLE_NOT_SET();
error ZERO_POT_AMOUNT();
error UNEXPECTED_FEED(address token);
error USE_BUY_TICKETS();
error USE_BUY_TICKETS_WITH();
error MAX_AMOUNT_IN_EXCEEDED(uint256 maxAmountIn, uint256 needed);
error ONLY_SWAPPER();
error EXPIRED();
error NOTHING_TO_CLAIM();

/// @notice deploys every winfall as a cheap EIP-1167 clone of one Pool implementation and owns all of them.
/// @dev this contract must own the chainlink vrf subscription, it adds each pool as a consumer when it's drawn.
///      roles: DEFAULT_ADMIN_ROLE grants/revokes roles and does the sensitive actions (implementation, rescue),
///      POOL_CREATOR_ROLE creates and runs pools, any number of accounts can hold it
contract PoolManager is IPoolManager, IPoolOwner, AccessControl, ReentrancyGuard {
    using EnumerableSet for EnumerableSet.AddressSet;

    bytes32 public constant POOL_CREATOR_ROLE = keccak256("POOL_CREATOR_ROLE");

    /// 100% in basis points (1 = 0.01%), feeBps and referralBps are both of the ticket price
    uint16 public constant FEE_DENOMINATOR = 10_000;
    uint16 public constant MAX_PROTOCOL_CUT = 5_000;
    /// a pool can only receive a rollover while it still sells tickets for at least this long, so everyone gets the
    /// chance to play for the money
    uint256 public constant MIN_ROLLOVER_OPEN_TIME = 24 hours;
    /// receives the protocol fee (feeBps) of every ticket
    address public feeTreasury;

    IVRFCoordinatorV2Plus public immutable VRF_COORDINATOR;
    /// subscription draws are requested on, also those of pools that already exist
    uint256 public vrfSubscriptionId;
    /// no draw is requested while the subscription holds less LINK (in juels). chainlink drops a request that stays
    /// unfunded for 24 hours, but it counts as pending forever, and no pool can be removed from a subscription with a
    /// pending request. 0 = not checked
    uint96 public minVrfBalance;
    /// most consumer slots freed along with one draw, which bounds its gas
    uint256 public constant MAX_RELEASES_PER_CALL = 5;
    /// pools that took a consumer slot which wasn't freed yet
    EnumerableSet.AddressSet private _vrfConsumers;

    /// Pool implementation new winfalls are cloned from
    address public poolImplementation;
    address[] public allPools;

    mapping(address => Winfall) private _winfalls;

    /// buys what a purchase with buyTicketsWith owes, out of the buyer's payment
    ISwapper public swapper;
    /// prices what the pot of a pool is owed when its paymentToken differs from its currency. it's never a dex price:
    /// those can be moved by whoever trades or provides liquidity in the pool it comes from
    IPriceOracle public priceOracle;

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
    /// emitted next to TicketsBought (whose buyer is the payer) when the tickets went to someone else
    event TicketsBoughtFor(address indexed pool, address indexed payer, address indexed to, uint256[] ticketIds);
    event ReferrerSet(address indexed buyer, address indexed referrer);
    event ReferralClaimed(address indexed referrer, address indexed token, uint256 amount);
    event SwapperSet(address indexed swapper);
    event PaidWithSwap(address indexed pool, address indexed buyer, address indexed tokenIn, uint256 amountIn);
    event PriceOracleSet(address indexed oracle);
    event ComplianceSet(address indexed compliance);
    event ClaimWindowsSet(address indexed currency, IPool.ClaimWindow[] tiers);
    event DefaultClaimWindowSet(uint64 window);
    event VrfSubscriptionCreated(uint256 indexed subId);
    event MinVrfBalanceSet(uint96 minBalance);
    event VrfConsumerReleased(address indexed pool, uint256 indexed subId);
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

    /// @notice swapper every buyTicketsWith purchase swaps through, from the next purchase on
    function setSwapper(address _swapper) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_swapper != address(0), ZERO_ADDRESS());
        swapper = ISwapper(_swapper);
        emit SwapperSet(_swapper);
    }

    /// @notice price oracle for pools whose paymentToken differs from their pot currency, every such pool uses it
    ///         from the next purchase on. it has to price the paymentToken and pot currency of all of them
    function setPriceOracle(address oracle) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(oracle != address(0), ZERO_ADDRESS());
        priceOracle = IPriceOracle(oracle);
        emit PriceOracleSet(oracle);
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

    /// @dev the coordinator is baked into an implementation. the subscription isn't checked: requestWinners sets it
    function _checkVrfConfig(address implementation) internal view {
        require(
            address(Pool(payable(implementation)).VRF_COORDINATOR()) == address(VRF_COORDINATOR), VRF_CONFIG_MISMATCH()
        );
    }

    /// @notice clones a new pool and initializes it with this manager as owner
    /// @param w fees / price / shares of the winfall, w.pool is ignored and set to the new clone
    /// @param feeds price feeds to give the pool's tokens where the oracle has none yet, a feed that's already set is
    ///        left alone. only for a pool whose pot is in another currency than its tickets, otherwise empty. passing
    ///        any is admin only: whoever picks a feed decides what every ticket puts into the pot
    /// @dev to add feeds this contract has to be the oracle's feedAdder
    function createPool(string calldata symbol, Winfall calldata w, FeedConfig[] calldata feeds)
        external
        onlyRole(POOL_CREATOR_ROLE)
        returns (address pool)
    {
        require(w.ticketPrice > 0, INVALID_TICKET_PRICE());
        // the referral is paid out of the fee, so it can't be bigger than the fee
        require(w.feeBps <= MAX_PROTOCOL_CUT && w.referralBps <= w.feeBps, INVALID_FEES());
        if (w.paymentToken != w.currency) {
            // swapping only between erc20s, use wrapped tokens (wbnb, weth) for native value
            require(w.paymentToken != address(0) && w.currency != address(0), NATIVE_SWAP_UNSUPPORTED());
            require(address(swapper) != address(0), SWAPPER_NOT_SET());
            require(address(priceOracle) != address(0), PRICE_ORACLE_NOT_SET());
            _addMissingFeeds(w, feeds);
            // reverts if either token has no live price, so a pool can't be created that nobody could buy into
            require(priceOracle.convert(w.paymentToken, w.currency, w.ticketPrice) > 0, ZERO_POT_AMOUNT());
        } else if (feeds.length > 0) {
            revert UNEXPECTED_FEED(feeds[0].token); // nothing to price
        }

        pool = _deployPool(symbol, w);

        _winfalls[pool] = w;
        _winfalls[pool].pool = pool;
        allPools.push(pool);
        _setPoolClaimRules(pool, w.currency);
        emit PoolCreated(pool, w.name, w.closeTime);
    }

    function _addMissingFeeds(Winfall calldata w, FeedConfig[] calldata feeds) internal {
        if (feeds.length == 0) return;
        _checkRole(DEFAULT_ADMIN_ROLE);
        for (uint256 i = 0; i < feeds.length; i++) {
            address token = feeds[i].token;
            require(token == w.paymentToken || token == w.currency, UNEXPECTED_FEED(token));
            priceOracle.addMissingFeed(token, feeds[i].aggregator, feeds[i].maxAge);
        }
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

    /// @notice starts the draw of a closed pool, or retries it. the pool takes one of the 100 consumer slots of the
    ///         current vrf subscription until its winners are picked (see onPoolDrawn). reverts while the subscription
    ///         holds less than minVrfBalance
    function requestWinners(address pool) external onlyRole(POOL_CREATOR_ROLE) returns (uint256 requestId) {
        IPool p = _pool(pool);
        // a pool without tickets is settled without a vrf request
        if (p.ticketsSold() + p.ticketsAirdropped() > 0) {
            _releaseDrawnPools(); // before this pool's own request, which blocks releases until it's answered
            _useVrfSubscription(pool);
        }
        return p.requestWinners();
    }

    /// @dev registers `pool` on the current subscription (no effect if it already is) and has it pay the draw from it
    function _useVrfSubscription(address pool) internal {
        uint256 subId = vrfSubscriptionId;
        uint256 min = minVrfBalance;
        if (min > 0) {
            (uint96 balance,,,,) = VRF_COORDINATOR.getSubscription(subId);
            require(balance >= min, VRF_BALANCE_TOO_LOW(balance, min));
        }
        if (Pool(payable(pool)).vrfSubscriptionId() != subId) {
            Pool(payable(pool)).setVrfSubscription(subId);
        }
        VRF_COORDINATOR.addConsumer(subId, pool);
        _vrfConsumers.add(pool);
    }

    /// @notice called by a pool of this manager when its winners were picked: frees its consumer slot, and those of
    ///         pools drawn earlier that couldn't be freed then
    function onPoolDrawn() external {
        _pool(msg.sender);
        _releaseDrawnPools();
    }

    /// @dev frees the slots of up to MAX_RELEASES_PER_CALL drawn pools, the latest first. chainlink refuses it while any
    ///      request on the subscription is pending: they're left for the next draw then
    function _releaseDrawnPools() internal {
        uint256 subId = vrfSubscriptionId;
        if (_vrfConsumers.length() == 0 || VRF_COORDINATOR.pendingRequestExists(subId)) return;
        uint256 released;
        // backwards: removing an entry moves the last one, which was already looked at, into its place
        for (uint256 i = _vrfConsumers.length(); i > 0 && released < MAX_RELEASES_PER_CALL; i--) {
            address pool = _vrfConsumers.at(i - 1);
            if (Pool(payable(pool)).vrfSubscriptionId() != subId) {
                _vrfConsumers.remove(pool); // its slot is on a replaced subscription, which doesn't matter anymore
            } else if (IPool(pool).drawn()) {
                try VRF_COORDINATOR.removeConsumer(subId, pool) {
                    _vrfConsumers.remove(pool);
                    released++;
                    emit VrfConsumerReleased(pool, subId);
                } catch {
                    return;
                }
            }
        }
    }

    /// @notice pools holding a consumer slot, chainlink allows 100 per subscription
    function vrfConsumers() external view returns (address[] memory) {
        return _vrfConsumers.values();
    }

    /// @notice moves the share of the prize positions nobody won in `fromPool`, and its forfeited and renounced prizes,
    ///         straight into `toPool`'s pot. it can be called again for prizes forfeited or renounced later.
    ///         the money can only go into another pool of this manager with the same pot currency that sells tickets
    ///         for at least MIN_ROLLOVER_OPEN_TIME more, never straight to a wallet
    function rollover(address fromPool, address toPool) external onlyRole(POOL_CREATOR_ROLE) returns (uint256 amount) {
        IPool from = _pool(fromPool);
        require(
            fromPool != toPool && _winfalls[toPool].pool != address(0)
                && _winfalls[toPool].currency == _winfalls[fromPool].currency,
            INVALID_ROLLOVER_TARGET()
        );
        // also rules out a pool that closed, whose seed may already be known
        uint256 earliest = block.timestamp + MIN_ROLLOVER_OPEN_TIME;
        uint256 closeTime = _winfalls[toPool].closeTime;
        require(closeTime >= earliest, ROLLOVER_TARGET_CLOSES_TOO_SOON(closeTime, earliest));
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

    /// @notice replaces the vrf subscription with a new one owned by this manager, for when the current one has no
    ///         consumer slots left and can't free any because of a request that was never answered. every draw
    ///         requested from now on uses it, also retries and pools that already exist. it starts without LINK:
    ///         fund it before the next draw
    function createVrfSubscription() external onlyRole(DEFAULT_ADMIN_ROLE) returns (uint256 subId) {
        subId = VRF_COORDINATOR.createSubscription();
        vrfSubscriptionId = subId;
        emit VrfSubscriptionCreated(subId);
    }

    function setMinVrfBalance(uint96 minBalance) external onlyRole(DEFAULT_ADMIN_ROLE) {
        minVrfBalance = minBalance;
        emit MinVrfBalanceSet(minBalance);
    }

    /// @notice offers vrf subscription `subId`, the current or a replaced one, to `newOwner` (e.g. a new manager, or a
    ///         wallet that cancels it to get its LINK back), who then has to accept it
    function transferVrfSubscription(uint256 subId, address newOwner) external onlyRole(DEFAULT_ADMIN_ROLE) {
        VRF_COORDINATOR.requestSubscriptionOwnerTransfer(subId, newOwner);
    }

    /// @notice frees the pool's slot on its vrf subscription by hand once its draw is done. normally not needed: slots
    ///         are freed when winners are picked, or with a later draw. a pool drawn without any ticket
    ///         never took one. chainlink refuses it while any pool of that subscription has a pending request
    function releaseVrfConsumer(address pool) external onlyRole(POOL_CREATOR_ROLE) {
        require(_pool(pool).drawn(), WINFALL_STILL_OPEN());
        uint256 subId = Pool(payable(pool)).vrfSubscriptionId();
        VRF_COORDINATOR.removeConsumer(subId, pool);
        _vrfConsumers.remove(pool);
        emit VrfConsumerReleased(pool, subId);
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
    ///         add any allowance. a pot in another currency than the tickets is valued at the price oracle
    function airdropsLeft(address pool) public view returns (uint256) {
        Winfall storage w = _winfalls[pool];
        require(w.pool != address(0), UNKNOWN_POOL(pool));
        uint256 seeded = seededPot(pool);
        if (seeded > 0 && w.paymentToken != w.currency) {
            seeded = priceOracle.convert(w.currency, w.paymentToken, seeded);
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
        _buy(pool, ticketIds, referrer, msg.sender);
    }

    /// @notice same as buyTickets, but the tickets are minted to `to` instead of msg.sender (e.g. a gift). msg.sender
    ///         still pays and is the buyer for the referral: `referrer` is recorded for msg.sender, not for `to`.
    ///         prizes go to whoever holds a winning ticket, so `to` needs to pass compliance to claim, not msg.sender.
    ///         a contract `to` must accept ERC721 tickets (onERC721Received)
    function buyTicketsFor(address pool, uint256[] calldata ticketIds, address to, address referrer)
        external
        payable
        nonReentrant
    {
        require(to != address(0), ZERO_ADDRESS());
        _buy(pool, ticketIds, referrer, to);
    }

    /// @dev buyTickets for msg.sender paying, `to` receiving the tickets
    function _buy(address pool, uint256[] calldata ticketIds, address referrer, address to) internal {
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
        _mint(pool, ticketIds, to, total, w, paidReferrer);
    }

    /// @notice buys tickets paying with `payment.tokenIn` (address(0) = native, with msg.value = maxAmountIn), swapped
    ///         on the buyer's account, along the paths they give, into exactly what the purchase owes. whatever of
    ///         maxAmountIn isn't needed is refunded.
    ///         - pot in the pool's paymentToken: tokenIn is swapped into exactly the ticket price (potPath).
    ///         - pot in another currency: the pool is owed the pot currency that the pot's part of the price is worth
    ///           at the price oracle, and the protocol its fee in paymentToken. the buyer's tokenIn buys exactly those
    ///           two amounts (potPath, feePath; a part that's already in the right token isn't swapped), also when
    ///           tokenIn is the paymentToken itself.
    ///         no dex price goes into what the pot is owed, so the pot gets its full amount whatever happens on the
    ///         dex: the paths and the market only change what the purchase costs the buyer, up to maxAmountIn.
    /// @param payment what the buyer pays with, their limit and deadline, and the swap paths (see Payment)
    /// @param referrer same as in buyTickets
    function buyTicketsWith(address pool, uint256[] calldata ticketIds, Payment calldata payment, address referrer)
        external
        payable
        nonReentrant
    {
        require(block.timestamp <= payment.deadline, EXPIRED());
        Winfall storage w = _checkBuy(pool, ticketIds.length);
        require(w.paymentToken != address(0), NATIVE_SWAP_UNSUPPORTED());
        require(address(swapper) != address(0), SWAPPER_NOT_SET());
        uint256 total = w.ticketPrice * ticketIds.length;
        address paidReferrer = _referrer(referrer);

        emit PaidWithSwap(pool, msg.sender, payment.tokenIn, _payWith(w, pool, total, payment, paidReferrer));
        _mint(pool, ticketIds, msg.sender, total, w, paidReferrer);
    }

    /// @dev takes the buyer's whole limit of tokenIn, delivers what the purchase owes out of it and gives the rest
    ///      back. returns what was spent
    function _payWith(Winfall storage w, address pool, uint256 total, Payment calldata payment, address referrer)
        internal
        returns (uint256 spent)
    {
        address tokenIn = payment.tokenIn;
        if (tokenIn == address(0)) {
            require(msg.value == payment.maxAmountIn, WRONG_PAYMENT(payment.maxAmountIn, msg.value));
        } else {
            require(msg.value == 0, WRONG_PAYMENT(0, msg.value));
            SafeERC20.safeTransferFrom(IERC20(tokenIn), msg.sender, address(this), payment.maxAmountIn);
        }

        if (w.paymentToken == w.currency) {
            require(tokenIn != w.paymentToken, USE_BUY_TICKETS());
            spent = _deliver(tokenIn, w.paymentToken, total, payment.maxAmountIn, payment.potPath, address(this));
            _distribute(w, pool, total, address(this), referrer);
        } else {
            uint256 fee = total * w.feeBps / FEE_DENOMINATOR;
            spent = _deliverPotAndFee(w, pool, total - fee, fee, payment);
            _payFee(w, total, fee, referrer);
        }

        uint256 left = payment.maxAmountIn - spent;
        if (left > 0) {
            if (tokenIn == address(0)) {
                _sendEth(msg.sender, left);
            } else {
                SafeERC20.safeTransfer(IERC20(tokenIn), msg.sender, left);
            }
        }
    }

    /// @dev pools whose pot is in another currency: buys the pot what its share of the price is worth in the pot
    ///      currency, and this contract the fee in paymentToken, out of the buyer's payment. returns what both cost
    function _deliverPotAndFee(Winfall storage w, address pool, uint256 potShare, uint256 fee, Payment calldata payment)
        internal
        returns (uint256 spent)
    {
        {
            // at the oracle's price: nothing done on a dex, in this transaction or before it, can move what the pot
            // is owed. the buyer's paths and the market only change what buying it costs them
            uint256 potAmount = priceOracle.convert(w.paymentToken, w.currency, potShare);
            require(potAmount > 0, ZERO_POT_AMOUNT());
            soldIntoPot[pool] += potAmount;
            spent = _deliver(payment.tokenIn, w.currency, potAmount, payment.maxAmountIn, payment.potPath, pool);
        }
        spent += _deliver(
            payment.tokenIn, w.paymentToken, fee, payment.maxAmountIn - spent, payment.feePath, address(this)
        );
    }

    /// @dev gets exactly `amountOut` of `tokenOut` to `recipient`, paid out of `budget` of `tokenIn` held by this
    ///      contract, swapped along the buyer's `path`. no swap if it's the same token. returns what it cost, unspent
    ///      input comes back here
    function _deliver(
        address tokenIn,
        address tokenOut,
        uint256 amountOut,
        uint256 budget,
        bytes calldata path,
        address recipient
    ) internal returns (uint256 cost) {
        if (amountOut == 0) return 0;
        if (tokenIn == tokenOut) {
            require(amountOut <= budget, MAX_AMOUNT_IN_EXCEEDED(budget, amountOut));
            if (recipient != address(this)) {
                SafeERC20.safeTransfer(IERC20(tokenOut), recipient, amountOut);
            }
            return amountOut;
        }
        if (tokenIn == address(0)) {
            return swapper.swapExactOut{value: budget}(
                address(0), tokenOut, amountOut, budget, path, recipient, address(this)
            );
        }
        SafeERC20.forceApprove(IERC20(tokenIn), address(swapper), budget);
        cost = swapper.swapExactOut(tokenIn, tokenOut, amountOut, budget, path, recipient, address(this));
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

    /// @param to who gets the tickets, msg.sender unless bought with buyTicketsFor
    /// @param referrer the referrer this purchase paid, address(0) if none
    function _mint(
        address pool,
        uint256[] calldata ticketIds,
        address to,
        uint256 total,
        Winfall storage w,
        address referrer
    ) internal {
        for (uint256 i = 0; i < ticketIds.length; i++) {
            IPool(pool).safeMint(to, ticketIds[i]);
        }
        if (to != msg.sender) emit TicketsBoughtFor(pool, msg.sender, to, ticketIds);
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
