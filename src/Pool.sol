// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.36;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {ERC721Enumerable} from "@openzeppelin/contracts/token/ERC721/extensions/ERC721Enumerable.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {IVRFCoordinatorV2Plus} from "@chainlink/contracts/src/v0.8/vrf/dev/interfaces/IVRFCoordinatorV2Plus.sol";
import {VRFV2PlusClient} from "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";
import {IPool, IPoolOwner} from "./interface/IPool.sol";
import {ICompliance} from "./interface/ICompliance.sol";
import {ClaimWindows} from "./libraries/ClaimWindows.sol";

/// @notice one lottery: nft tickets, a pot, one chainlink vrf draw. every prize position has its own difficulty, the
///         chance that nobody wins it. winners are paid their share of the pot, the share of the positions nobody
///         won can only leave through rollover() into another pool.
/// @dev cloned by PoolManager, which owns every pool
contract Pool is IPool, ERC721Enumerable, Ownable, ReentrancyGuard, Initializable {
    using Strings for address;

    uint16 public constant BPS = 10_000;
    /// a prize position misses at most 90% of the time
    uint16 public constant MAX_DIFFICULTY_BPS = 9_000;
    /// pickWinners() draws every position in one transaction, which has to fit bnb chain's cap of 2^24 gas per
    /// transaction. 100 positions take about 6 million
    uint256 public constant MAX_POSITIONS = 100;
    /// longest time a pool can sell tickets, so a wrong closeTime (e.g. in milliseconds) can't lock its pot for good
    uint256 public constant MAX_DURATION = 365 days;

    // chainlink vrf v2.5, set on the implementation and shared by its clones
    IVRFCoordinatorV2Plus public immutable VRF_COORDINATOR;
    bytes32 public immutable vrfKeyHash;
    /// the subscription draws are paid from unless the owner sets another one with setVrfSubscription()
    uint256 private immutable DEFAULT_VRF_SUBSCRIPTION;
    uint32 public constant VRF_CALLBACK_GAS_LIMIT = 100_000;
    uint16 public constant VRF_REQUEST_CONFIRMATIONS = 3;
    /// gas pickWinners() needs left to report the draw to the owner, which frees vrf consumer slots with it (about 1.2
    /// million at most with 100 slots taken). only what's used is paid
    uint256 public constant DRAWN_CALLBACK_GAS = 3_000_000;
    /// wait before an unanswered vrf request can be retried
    uint256 public constant VRF_RETRY_DELAY = 10 minutes;
    /// gas cap per native payout in distribute(), so a winner contract can't burn the caller's gas
    uint256 public constant DISTRIBUTE_ETH_GAS = 50_000;

    string private _baseUri;
    string private _poolName;
    string private _poolSymbol;
    PoolConfig public winfall;

    /// tickets that were bought
    uint256 public ticketsSold;
    /// tickets that were given away
    uint256 public ticketsAirdropped;

    // ---- vrf ----

    /// set by the owner, 0 = DEFAULT_VRF_SUBSCRIPTION
    uint256 private _vrfSubscription;
    /// latest request, earlier ones stay valid
    uint256 public vrfRequestId;
    uint256 public vrfRequestedAt;
    mapping(uint256 => bool) public isVrfRequest;
    uint256 public randomSeed;
    bool public randomnessFulfilled;

    // ---- draw and payout ----

    /// winners picked, possibly none
    bool public drawn;
    /// winning ticket ids, in draw order
    uint256[] public winners;
    /// index into winnerShares each winner won
    uint256[] public winnerPositions;
    /// sum of the shares of the positions that were won
    uint256 public wonShares;
    /// pot at the first payout or rollover, every amount is computed from it
    uint256 public potSnapshot;
    bool public potSnapshotTaken;
    mapping(uint256 => bool) public prizeClaimed;
    /// who winner `index`'s prize was paid to, fixed at claim time
    mapping(uint256 => address) public prizePaidTo;
    uint256 public claimedCount;
    uint256 public distributeCursor;
    /// the share of the positions nobody won was rolled over
    bool public rolledOver;

    // ---- compliance ----

    /// who may receive prizes, address(0) = anyone
    address public compliance;
    /// when the winners were picked, claim deadlines count from it
    uint256 public drawnAt;
    /// prizes taken away because their holder isn't compliant (see forfeit)
    mapping(uint256 => bool) public prizeForfeited;
    /// forfeited prize money that wasn't rolled over yet
    uint256 public forfeitedPending;
    /// claim windows by prize size, fixed before the first ticket
    ClaimWindow[] private _claimWindows;

    /// @dev the implementation is locked, only clones get initialized
    constructor(address _vrfCoordinator, bytes32 _vrfKeyHash, uint256 _vrfSubscriptionId)
        ERC721("", "")
        Ownable(msg.sender)
    {
        VRF_COORDINATOR = IVRFCoordinatorV2Plus(_vrfCoordinator);
        vrfKeyHash = _vrfKeyHash;
        DEFAULT_VRF_SUBSCRIPTION = _vrfSubscriptionId;
        _disableInitializers();
    }

    function initialize(
        address initialOwner,
        string calldata name_,
        string calldata symbol_,
        PoolConfig calldata _winfall
    ) external initializer {
        require(initialOwner != address(0), OwnableInvalidOwner(address(0)));
        uint256 positions = _winfall.totalWinners;
        require(positions > 0 && _winfall.winnerShares.length == positions, INVALID_WINNER_SHARES());
        require(
            _winfall.difficultiesBps.length == 0 || _winfall.difficultiesBps.length == positions, INVALID_DIFFICULTIES()
        );
        require(positions <= MAX_POSITIONS, TOO_MANY_POSITIONS(positions, MAX_POSITIONS));
        uint256 shares;
        for (uint256 i = 0; i < positions; i++) {
            require(_winfall.winnerShares[i] > 0, INVALID_WINNER_SHARES());
            shares += _winfall.winnerShares[i];
        }
        // shares are the prize split in bps, so a typo can't silently change everyone's cut
        require(shares == BPS, INVALID_WINNER_SHARES());
        for (uint256 i = 0; i < _winfall.difficultiesBps.length; i++) {
            require(_winfall.difficultiesBps[i] <= MAX_DIFFICULTY_BPS, INVALID_DIFFICULTIES());
        }
        require(
            _winfall.closeTime > block.timestamp && _winfall.closeTime <= block.timestamp + MAX_DURATION,
            INVALID_CLOSE_TIME()
        );

        winfall = _winfall;
        _poolName = name_;
        _poolSymbol = symbol_;
        _baseUri = "https://winfall/pool/";
        _transferOwnership(initialOwner);
    }

    function name() public view override returns (string memory) {
        return _poolName;
    }

    function symbol() public view override returns (string memory) {
        return _poolSymbol;
    }

    // ---- tickets ----

    function safeMint(address to, uint256 tokenId) public onlyOwner {
        require(isOpen(), POOL_CLOSED());
        require(_ownerOf(tokenId) == address(0), TICKET_TAKEN(tokenId));
        _safeMint(to, tokenId);
        ticketsSold += 1;
    }

    /// @notice mints a free ticket that takes part in the draw like a bought one. the owner (PoolManager) limits how
    ///         many can be given away
    function airdrop(address to, uint256 tokenId) external onlyOwner {
        require(isOpen(), POOL_CLOSED());
        require(_ownerOf(tokenId) == address(0), TICKET_TAKEN(tokenId));
        _safeMint(to, tokenId);
        ticketsAirdropped += 1;
        emit TicketAirdropped(to, tokenId);
    }

    /// @notice every ticket id `owner` holds in this pool. for very large holdings page through balanceOf and
    ///         tokenOfOwnerByIndex instead
    function ticketsOf(address owner) external view returns (uint256[] memory ids) {
        uint256 count = balanceOf(owner);
        ids = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            ids[i] = tokenOfOwnerByIndex(owner, i);
        }
    }

    /// @notice `ticketId` is already sold (ownerOf reverts for unknown ids, this doesn't)
    function ticketExists(uint256 ticketId) public view returns (bool) {
        return _ownerOf(ticketId) != address(0);
    }

    function isOpen() public view returns (bool) {
        return block.timestamp < winfall.closeTime;
    }

    /// @notice chance in bps that prize position `index` has no winner
    function difficultyOf(uint256 index) public view returns (uint16) {
        return winfall.difficultiesBps.length == 0 ? 0 : winfall.difficultiesBps[index];
    }

    // ---- draw ----

    /// @notice the chainlink subscription the next draw request is paid from
    function vrfSubscriptionId() public view returns (uint256) {
        return _vrfSubscription == 0 ? DEFAULT_VRF_SUBSCRIPTION : _vrfSubscription;
    }

    /// @notice pays draw requests from `subId` from now on. requests already sent stay valid
    function setVrfSubscription(uint256 subId) external onlyOwner {
        _vrfSubscription = subId;
    }

    /// @notice after close, asks chainlink vrf for the seed. a pool that sold no tickets needs no draw: it's marked
    ///         drawn without winners right away and returns 0
    /// @dev can be retried after VRF_RETRY_DELAY. earlier requests stay valid, so a retry can't cancel a seed that's
    ///      already on its way
    function requestWinners() external onlyOwner returns (uint256 requestId) {
        require(block.timestamp >= winfall.closeTime, POOL_OPEN());
        require(!drawn, WINNERS_ALREADY_PICKED());
        require(!randomnessFulfilled, RANDOMNESS_ALREADY_FULFILLED());

        if (totalSupply() == 0) {
            drawn = true;
            drawnAt = block.timestamp;
            emit WinnersPicked(winners);
            return 0;
        }

        uint256 oldRequestId = vrfRequestId;
        require(oldRequestId == 0 || block.timestamp >= vrfRequestedAt + VRF_RETRY_DELAY, DRAW_ALREADY_STARTED());
        requestId = VRF_COORDINATOR.requestRandomWords(
            VRFV2PlusClient.RandomWordsRequest({
                keyHash: vrfKeyHash,
                subId: vrfSubscriptionId(),
                requestConfirmations: VRF_REQUEST_CONFIRMATIONS,
                callbackGasLimit: VRF_CALLBACK_GAS_LIMIT,
                numWords: 1,
                extraArgs: VRFV2PlusClient._argsToBytes(VRFV2PlusClient.ExtraArgsV1({nativePayment: false}))
            })
        );

        isVrfRequest[requestId] = true;
        vrfRequestId = requestId;
        vrfRequestedAt = block.timestamp;
        if (oldRequestId != 0) {
            emit WinnersRequestRetried(oldRequestId, requestId);
        }
        emit WinnersRequested(requestId);
    }

    /// @notice vrf callback. the first answer becomes the seed, later ones are ignored
    function rawFulfillRandomWords(uint256 requestId, uint256[] calldata randomWords) external {
        require(msg.sender == address(VRF_COORDINATOR), ONLY_VRF_COORDINATOR(msg.sender));
        require(isVrfRequest[requestId], UNKNOWN_VRF_REQUEST(requestId));
        if (randomnessFulfilled) {
            emit LateFulfillmentIgnored(requestId);
            return;
        }
        randomSeed = randomWords[0];
        randomnessFulfilled = true;
        emit RandomnessFulfilled(requestId, randomWords[0]);
    }

    /// @notice draws every prize position: it first misses with its own difficulty, otherwise it wins a ticket that
    ///         hasn't won yet. positions that miss (or find no ticket left) have no winner, their share rolls over
    function pickWinners() external returns (uint256[] memory) {
        require(randomnessFulfilled, RANDOMNESS_PENDING());
        require(!drawn, WINNERS_ALREADY_PICKED());
        drawn = true;
        drawnAt = block.timestamp;

        // tickets are never burned, so the enumerable list keeps its order: index i is the i-th ticket minted
        uint256 total = totalSupply();
        uint256 positions = winfall.totalWinners;
        uint256 seed = randomSeed;
        // partial fisher-yates over ticket indexes, only the positions a swap touched are kept in memory
        uint256 maxHits = positions < total ? positions : total;
        uint256[] memory movedPos = new uint256[](maxHits);
        uint256[] memory movedVal = new uint256[](maxHits);
        uint256 moved = 0;
        uint256 hits = 0;
        for (uint256 i = 0; i < positions && hits < total; i++) {
            if (uint256(keccak256(abi.encode(seed, "miss", i))) % BPS < difficultyOf(i)) {
                continue;
            }
            uint256 j = hits + (uint256(keccak256(abi.encode(seed, i))) % (total - hits));
            uint256 picked = _indexAt(j, movedPos, movedVal, moved);
            if (j != hits) {
                moved = _setIndexAt(j, _indexAt(hits, movedPos, movedVal, moved), movedPos, movedVal, moved);
            }
            winners.push(tokenByIndex(picked));
            winnerPositions.push(i);
            wonShares += winfall.winnerShares[i];
            hits++;
        }

        emit WinnersPicked(winners);
        // lets the manager free this pool's vrf consumer slot. the draw stands whether that works or not. without the gas
        // check, a wallet's gas estimate could settle on a limit at which the draw works but freeing the slot doesn't
        require(gasleft() >= DRAWN_CALLBACK_GAS, NOT_ENOUGH_GAS(DRAWN_CALLBACK_GAS));
        (bool ok,) = owner().call(abi.encodeCall(IPoolOwner.onPoolDrawn, ()));
        ok;
        return winners;
    }

    function _indexAt(uint256 pos, uint256[] memory movedPos, uint256[] memory movedVal, uint256 moved)
        private
        pure
        returns (uint256)
    {
        for (uint256 k = 0; k < moved; k++) {
            if (movedPos[k] == pos) {
                return movedVal[k];
            }
        }
        return pos;
    }

    /// @dev returns the new number of moved positions
    function _setIndexAt(uint256 pos, uint256 val, uint256[] memory movedPos, uint256[] memory movedVal, uint256 moved)
        private
        pure
        returns (uint256)
    {
        for (uint256 k = 0; k < moved; k++) {
            if (movedPos[k] == pos) {
                movedVal[k] = val;
                return moved;
            }
        }
        movedPos[moved] = pos;
        movedVal[moved] = val;
        return moved + 1;
    }

    // ---- payout ----

    /// @notice pays winner `index` (into getWinners()) to the current holder of that ticket, who has to be compliant
    function claim(uint256 index) external nonReentrant returns (uint256 amount) {
        require(winners.length > 0, WINNERS_NOT_PICKED());
        uint256 ticketId = winners[index];
        require(ownerOf(ticketId) == msg.sender, NOT_TICKET_OWNER());
        require(!prizeClaimed[index], ALREADY_CLAIMED(index));
        require(isCompliant(msg.sender), NOT_COMPLIANT(msg.sender));

        _takePotSnapshot();
        amount = _prizeOf(index);
        prizeClaimed[index] = true;
        prizePaidTo[index] = msg.sender;
        claimedCount += 1;
        emit PrizeClaimed(index, ticketId, msg.sender, amount);

        if (winfall.currency == address(0)) {
            (bool ok,) = payable(msg.sender).call{value: amount}("");
            require(ok, "prize transfer failed");
        } else {
            SafeERC20.safeTransfer(IERC20(winfall.currency), msg.sender, amount);
        }
    }

    /// @notice pushes up to maxWinners unclaimed prizes to the ticket holders. a failed transfer or a holder that
    ///         isn't compliant yet is skipped and not tried again here: use distributeTo() for that winner, or they
    ///         claim() themselves
    function distribute(uint256 maxWinners) external nonReentrant returns (uint256 paid) {
        uint256 total = winners.length;
        require(total > 0, WINNERS_NOT_PICKED());
        _takePotSnapshot();

        uint256 i = distributeCursor;
        uint256 handled = 0;
        for (; i < total && handled < maxWinners; i++) {
            if (prizeClaimed[i]) {
                continue;
            }
            handled++;
            if (_payWinner(i)) paid++;
        }
        distributeCursor = i;
    }

    /// @notice pushes the prizes of the winners `indexes` to the ticket holders, also those distribute() already went
    ///         past, e.g. because they passed kyc since. winners that are settled, not compliant or can't be paid are
    ///         skipped
    function distributeTo(uint256[] calldata indexes) external nonReentrant returns (uint256 paid) {
        require(winners.length > 0, WINNERS_NOT_PICKED());
        _takePotSnapshot();
        for (uint256 k = 0; k < indexes.length; k++) {
            if (!prizeClaimed[indexes[k]] && _payWinner(indexes[k])) paid++;
        }
    }

    /// @dev pays winner `index`, whose prize is unclaimed, unless its holder isn't compliant or the transfer fails
    function _payWinner(uint256 index) internal returns (bool) {
        uint256 ticketId = winners[index];
        address to = ownerOf(ticketId);
        uint256 amount = _prizeOf(index);
        if (!isCompliant(to)) {
            emit PrizeAwaitingCompliance(index, ticketId, to, amount);
            return false;
        }
        prizeClaimed[index] = true;
        claimedCount += 1;

        if (_tryPay(to, amount)) {
            prizePaidTo[index] = to;
            emit PrizeClaimed(index, ticketId, to, amount);
            return true;
        }
        prizeClaimed[index] = false;
        claimedCount -= 1;
        emit PrizeTransferFailed(index, ticketId, to, amount);
        return false;
    }

    /// @notice takes winner `index`'s unclaimed prize away once its claim deadline passed and its holder still isn't
    ///         compliant (declined or never checked, both the same). a compliant holder never loses a prize.
    ///         the money is rolled over with the next rollover()
    function forfeit(uint256 index) external onlyOwner nonReentrant returns (uint256 amount) {
        require(winners.length > 0, WINNERS_NOT_PICKED());
        uint256 ticketId = winners[index];
        require(!prizeClaimed[index], ALREADY_CLAIMED(index));
        uint256 deadline = claimDeadline(index);
        require(block.timestamp >= deadline, CLAIM_WINDOW_OPEN(deadline));
        address holder = ownerOf(ticketId);
        require(!isCompliant(holder), HOLDER_COMPLIANT(holder));
        amount = _forfeit(index);
        emit PrizeForfeited(index, ticketId, holder, amount);
    }

    /// @notice the holder of winning ticket `index` gives up its prize, e.g. because they won't do kyc. it can't be
    ///         undone: the prize is treated like a forfeited one and can be rolled over right away, without waiting
    ///         for the claim deadline
    function renounce(uint256 index) external nonReentrant returns (uint256 amount) {
        require(winners.length > 0, WINNERS_NOT_PICKED());
        uint256 ticketId = winners[index];
        require(ownerOf(ticketId) == msg.sender, NOT_TICKET_OWNER());
        require(!prizeClaimed[index], ALREADY_CLAIMED(index));
        amount = _forfeit(index);
        emit PrizeRenounced(index, ticketId, msg.sender, amount);
    }

    /// @dev settles winner `index` without paying it, the prize waits for the next rollover
    function _forfeit(uint256 index) internal returns (uint256 amount) {
        _takePotSnapshot();
        amount = _prizeOf(index);
        prizeClaimed[index] = true;
        prizeForfeited[index] = true;
        claimedCount += 1;
        forfeitedPending += amount;
    }

    /// @notice sends the share of the positions nobody won (once) and the prizes forfeited since the last rollover to
    ///         `to`. the owner (PoolManager) only passes pools it created, so this money can't go anywhere but into
    ///         another pool's pot
    function rollover(address to) external onlyOwner nonReentrant returns (uint256 amount) {
        require(drawn, WINNERS_NOT_PICKED());
        _takePotSnapshot();
        amount = (rolledOver ? 0 : _unwonAmount()) + forfeitedPending;
        if (amount == 0) {
            if (rolledOver) revert ALREADY_ROLLED_OVER();
            revert NOTHING_TO_ROLL_OVER();
        }
        rolledOver = true;
        forfeitedPending = 0;
        emit RolledOver(to, amount);

        if (winfall.currency == address(0)) {
            (bool ok,) = payable(to).call{value: amount}("");
            require(ok, "rollover transfer failed");
        } else {
            SafeERC20.safeTransfer(IERC20(winfall.currency), to, amount);
        }
    }

    function rolloverAmount() external view returns (uint256) {
        if (!drawn) {
            return 0;
        }
        return (rolledOver ? 0 : _pot() * (BPS - wonShares) / BPS) + forfeitedPending;
    }

    /// @notice `wallet` may receive prizes
    function isCompliant(address wallet) public view returns (bool) {
        return compliance == address(0) || ICompliance(compliance).isCompliant(wallet);
    }

    /// @notice prizes are only paid to wallets `compliance` approves, address(0) to pay anyone
    function setCompliance(address compliance_) external onlyOwner {
        compliance = compliance_;
        emit ComplianceSet(compliance_);
    }

    /// @notice the claim windows by prize size. set once, before any ticket exists, so they can't change for
    ///         anyone who bought in
    function setClaimWindows(ClaimWindow[] calldata tiers) external onlyOwner {
        require(_claimWindows.length == 0 && totalSupply() == 0, CLAIM_WINDOWS_FIXED());
        ClaimWindows.validate(tiers);
        for (uint256 i = 0; i < tiers.length; i++) {
            _claimWindows.push(tiers[i]);
        }
        emit ClaimWindowsSet(tiers);
    }

    function claimWindows() external view returns (ClaimWindow[] memory) {
        return _claimWindows;
    }

    function claimWindowOf(uint256 prize) public view returns (uint64) {
        require(_claimWindows.length > 0, NO_CLAIM_WINDOWS());
        return ClaimWindows.windowOf(_claimWindows, prize);
    }

    function claimDeadline(uint256 index) public view returns (uint256) {
        require(drawn, WINNERS_NOT_PICKED());
        return drawnAt + claimWindowOf(_pot() * winfall.winnerShares[winnerPositions[index]] / BPS);
    }

    function forfeitable(uint256 index) external view returns (bool) {
        if (compliance == address(0) || !drawn || index >= winners.length || prizeClaimed[index]) {
            return false;
        }
        if (_claimWindows.length == 0 || block.timestamp < claimDeadline(index)) {
            return false;
        }
        return !isCompliant(ownerOf(winners[index]));
    }

    function pot() external view returns (uint256) {
        return _pot();
    }

    /// @dev the snapshot once it's taken, the current balance before
    function _pot() internal view returns (uint256) {
        return potSnapshotTaken ? potSnapshot : _potBalance();
    }

    function _unwonAmount() internal view returns (uint256) {
        return potSnapshot * (BPS - wonShares) / BPS;
    }

    function _takePotSnapshot() internal {
        if (potSnapshotTaken) {
            return;
        }
        uint256 balance = _potBalance();
        require(balance > 0, EMPTY_POT());
        potSnapshot = balance;
        potSnapshotTaken = true;
        emit PotSnapshotTaken(balance);
    }

    function _prizeOf(uint256 index) internal view returns (uint256) {
        return potSnapshot * winfall.winnerShares[winnerPositions[index]] / BPS;
    }

    /// @dev never reverts on a bad recipient
    function _tryPay(address to, uint256 amount) internal returns (bool ok) {
        if (winfall.currency == address(0)) {
            uint256 gasLimit = DISTRIBUTE_ETH_GAS;
            assembly {
                ok := call(gasLimit, to, amount, 0, 0, 0, 0)
            }
        } else {
            ok = SafeERC20.trySafeTransfer(IERC20(winfall.currency), to, amount);
        }
    }

    /// @notice the draw is done and every winner (if any) was paid or forfeited
    function allClaimed() public view returns (bool) {
        return drawn && claimedCount == winners.length;
    }

    function _potBalance() internal view returns (uint256) {
        if (winfall.currency == address(0)) {
            return address(this).balance;
        }
        return IERC20(winfall.currency).balanceOf(address(this));
    }

    // ---- views ----

    function getConfig() external view returns (PoolConfig memory) {
        return winfall;
    }

    function getWinners() external view returns (uint256[] memory) {
        return winners;
    }

    function winnersInfo() external view returns (WinnerInfo[] memory info) {
        uint256 potSize = _pot();
        info = new WinnerInfo[](winners.length);
        for (uint256 k = 0; k < info.length; k++) {
            uint256 position = winnerPositions[k];
            info[k] = WinnerInfo({
                ticketId: winners[k],
                position: position,
                holder: winnerAt(k),
                prize: potSize * winfall.winnerShares[position] / BPS,
                claimed: prizeClaimed[k],
                forfeited: prizeForfeited[k]
            });
        }
    }

    function prizes() external view returns (uint256[] memory amounts) {
        uint256 potSize = _pot();
        amounts = new uint256[](winfall.totalWinners);
        for (uint256 i = 0; i < amounts.length; i++) {
            amounts[i] = potSize * winfall.winnerShares[i] / BPS;
        }
    }

    /// @notice what winner `index` wins: from the pot snapshot once it's taken, the current pot before that
    function prizeOf(uint256 index) external view returns (uint256) {
        return _pot() * winfall.winnerShares[winnerPositions[index]] / BPS;
    }

    function winnerCount() external view returns (uint256) {
        return winners.length;
    }

    /// @notice who was paid winner `index`'s prize (address(0) if it was forfeited), or the ticket's current holder
    ///         while it's unclaimed
    function winnerAt(uint256 index) public view returns (address) {
        return prizeClaimed[index] ? prizePaidTo[index] : ownerOf(winners[index]);
    }

    function _baseURI() internal view override returns (string memory) {
        return string.concat(_baseUri, address(this).toHexString(), "/ticket/");
    }

    function baseURI() external view returns (string memory) {
        return _baseURI();
    }

    function setBaseURI(string calldata newBaseURI) external onlyOwner {
        _baseUri = newBaseURI;
    }

    /// @notice the pot currency can be rescued while the pool has no ticket at all, or once every winner was paid.
    ///         other tokens can always be rescued. the pool itself doesn't protect the unwon share or rolled over
    ///         money here: its owner does (PoolManager.rescuePoolFunds), so never give a pool another owner
    function rescueFunds(address token, address to, uint256 amount) external onlyOwner {
        require(to != address(0), "cannot rescue to zero address");
        if (token == winfall.currency) {
            require(totalSupply() == 0 || allClaimed(), "pot locked until every winner has claimed");
        }

        if (token == address(0)) {
            uint256 balance = address(this).balance;
            if (amount == type(uint256).max) {
                amount = balance;
            }
            require(amount <= balance, "insufficient balance");
            (bool ok,) = payable(to).call{value: amount}("");
            require(ok, "eth rescue failed");
        } else {
            if (amount == type(uint256).max) {
                amount = IERC20(token).balanceOf(address(this));
            }
            SafeERC20.safeTransfer(IERC20(token), to, amount);
        }
    }

    /// @notice the pool closed without any ticket and its pot wasn't touched yet
    function unsoldAndClosed() public view returns (bool) {
        return totalSupply() == 0 && block.timestamp >= winfall.closeTime && !potSnapshotTaken;
    }

    receive() external payable {}
}
