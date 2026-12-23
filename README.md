# Winfall

On-chain lottery pools on BNB Chain. Each round is a pool of NFT tickets. When sales close, Chainlink VRF provides the randomness, winners are drawn and the pot is paid out by prize share. Tickets can be priced in a stable token such as USDT while the pot is held in another token such as BTCB. What the pot is owed is priced with Chainlink price feeds, and bought on PancakeSwap V3 with the buyer's payment.

Built with [Foundry](https://book.getfoundry.sh/).

## Contracts

| Contract | Role |
|---|---|
| [`PoolManager`](src/PoolManager.sol) | Creates pools, sells tickets, splits fees and referral cuts, and owns every pool. |
| [`Pool`](src/Pool.sol) | One lottery: ERC721 tickets, the pot, the VRF draw, prize claims, and the rollover of prizes nobody won. Deployed once as an implementation; every lottery is a cheap EIP-1167 clone of it. |
| [`ChainlinkPriceOracle`](src/ChainlinkPriceOracle.sol) | Token prices from Chainlink USD feeds, with a staleness limit per feed. Prices what the pot of a pool is owed when its tickets are priced in another token. |
| [`Compliance`](src/Compliance.sol) | KYC status of wallets, written by the KYC backend. Pools pay prizes only to wallets it approves. |
| [`PancakeV3Swapper`](src/PancakeV3Swapper.sol) | Exact-output swaps on PancakeSwap V3 along the paths buyers pick. It routes and prices nothing itself. |
| [`IPool`](src/interface/IPool.sol), [`ISwapper`](src/interface/ISwapper.sol), [`IPriceOracle`](src/interface/IPriceOracle.sol), [`IPoolManager`](src/interface/IPoolManager.sol) | The interfaces the contracts talk through. `IPool` doesn't depend on the randomness source, `ISwapper` doesn't depend on the DEX and `IPriceOracle` doesn't depend on the price source, so each can be replaced. |

```text
  buyer
    |  buyTickets / buyTicketsWith
    v
  PoolManager --------- clone + initialize ---------> Pool (one per round)
    |                                                   ^         ^
    +--> protocol fee ------> feeTreasury               |         |
    |                                                   |         |
    +--> referral cut ------> referral earnings         |         |
    |                         (claimReferral)           |         |
    |                                                   |         |
    +--> pot share, same currency ----------------------+         |
    |                                                   |         |
    +--> pot share, other currency                      |         |
           |   amount owed: ChainlinkPriceOracle        |         |
           v                                            |         |
         PancakeV3Swapper --> PancakeSwap V3 -----------+         |
         (bought along the buyer's path)                          |
                                                                  |
  Chainlink VRF ------------- random seed ------------------------+
```

## Pool lifecycle

1. **Create.** An account with `POOL_CREATOR_ROLE` calls `PoolManager.createPool(symbol, winfall, feeds)`. The manager clones `Pool`, and initializes it with itself as owner. When the payment token differs from the pot currency, both need a live price in the price oracle, or creation reverts; `feeds` can add missing ones (see [Deployment](#deployment)), otherwise it's empty.
2. **Sell.** Buyers call `buyTickets` or `buyTicketsWith` until the pool's `closeTime`. Buyers choose their own ticket numbers, and the ticket's NFT id is that number. The whole batch reverts with `TICKET_TAKEN` if any number is already sold. Frontends can check a number first with `Pool.ticketExists(id)`. The ticket NFT is enumerable: `Pool.ticketsOf(owner)` returns every ticket id an address holds in that pool (or page with `balanceOf` and `tokenOfOwnerByIndex`), and `totalSupply` / `tokenByIndex` list all tickets of the pool in the order they were minted.
3. **Request randomness.** After `closeTime`, a pool creator calls `PoolManager.requestWinners(pool)`, which registers the pool on the VRF subscription and sends one VRF request. It reverts with `VRF_BALANCE_TOO_LOW` while the subscription holds less LINK than `minVrfBalance`.
   - If no answer arrives within `VRF_RETRY_DELAY` (10 minutes), the request can be sent again.
   - Earlier requests stay valid, and whichever answer arrives first becomes the seed. A retry therefore can't cancel a seed that is already on its way.
   - A pool that sold no tickets needs no draw: it's marked as drawn without winners straight away.
4. **Draw.** Once the seed has arrived, anyone calls `Pool.pickWinners()`. It needs a gas limit about 3 million above what it uses (`DRAWN_CALLBACK_GAS`), which gas estimates include; unused gas isn't paid. Each prize position first misses with its own difficulty (see below); otherwise it wins a ticket that hasn't won yet, picked with a partial Fisher-Yates shuffle over ticket indexes. Gas grows with the number of winners, not the number of tickets, and the full ticket list is never copied.
5. **Pay out.**
   - The first `claim`, `distribute` or `rollover` records the pot size (`potSnapshot`). Money added after that doesn't change any amount.
   - `Pool.pot()` and `PoolManager.getPrizePool(pool)` return the live balance until that snapshot, and the snapshot from then on, so the reported pot doesn't shrink as prizes are paid.
   - The winner of position `i` receives `potSnapshot * winnerShares[i] / 10_000`. The shares are the prize split in basis points and must add up to exactly 10,000, so `[5000, 3000, 2000]` is 50% / 30% / 20%.
   - With KYC on (the default, see [KYC](#kyc)), prizes are only paid to approved wallets.
   - `claim(index)`: the current holder of the winning ticket pulls their prize. `index` is the winner's place in `getWinners()`, not the prize position.
   - Views for frontends: `winnersInfo()` returns every winner's ticket, prize position, holder, prize and claim status in one call. The holder is the ticket's current owner until the prize is claimed, and the address that was paid (`prizePaidTo`) after that. `prizes()` gives what each position pays, using the current pot before the snapshot.
   - `distribute(maxWinners)`: anyone can push prizes in batches. A failed transfer, or a holder that hasn't passed KYC yet, is skipped instead of reverting. `distribute` doesn't come back to skipped winners.
   - `distributeTo(indexes)`: anyone can push the prizes of specific winners, including those `distribute` skipped, for example once they pass KYC. Those winners can also `claim`.
6. **Roll over.** The shares of the positions nobody won stay in the pool until a pool creator calls `PoolManager.rollover(fromPool, toPool)` (see below). Winners don't have to wait for it.
7. **Clean up.**
   - `PoolManager.releaseVrfConsumer(pool)` frees a pool's slot on the VRF subscription by hand. It's normally not needed, see [VRF subscription](#vrf-subscription).
   - Once every winner has been paid and the unwon share has been rolled over, the admin can recover leftover dust or late top-ups with `rescuePoolFunds`.
   - A pool that closed without a single ticket, sold or airdropped, gives its seeded money back: `rescuePoolFunds` lets the admin withdraw up to `seededPot(pool)`. Money that rolled over into it still has to be rolled on.
   - Tokens other than the pot currency (and stray BNB in a token pool) can be rescued at any time.

## Difficulty and rollover

- **Difficulty per prize position:** `difficultiesBps[i]` is the chance, in basis points, that position `i` has no winner. `[9000, 5000, 0]` makes 1st place miss 90% of the time, 2nd place 50%, and 3rd place always won. An empty list means every position is always won. The cap is 9,000 (`MAX_DIFFICULTY_BPS`), so every position has at least a 10% chance of being won.
- **Too few tickets:** a position also has no winner when there are fewer tickets than positions.
- **Unwon shares aren't split among the winners.** Each winner gets exactly their own position's share. The rest, `potSnapshot * unwon shares / 10_000`, is what `rolloverAmount()` reports.
- **Rollover moves that money from pool to pool:** `PoolManager.rollover(fromPool, toPool)` sends it straight into `toPool`'s pot. `toPool` must be another pool of this manager with the same pot currency that still sells tickets for at least 24 hours (`MIN_ROLLOVER_OPEN_TIME`), so everyone has time to play for the money. It can't be sent straight to a wallet. The unwon share moves once per pool; prizes forfeited or renounced later can be rolled over with another call.
- **The admin can't take the unwon share.** `rescuePoolFunds` refuses the pot currency until every winner is paid and the rest has been rolled over. The one exception is a pool that closed without any ticket: its seeded money can be withdrawn, because nobody has a stake in it. Rolled-over money never can.
- **A jackpot ends with a guaranteed pool:** to make sure a rolled-over pot is finally paid, the operator creates a pool with no difficulties and rolls into it. That is operator policy; the contracts don't force it.

## KYC

- **On by default.** `Deploy.s.sol` deploys `Compliance` and sets it on the manager, so every new pool pays prizes only to wallets with the status `Approved`. Anyone can still buy tickets.
- **Approving winners:** the account with `KYC_ROLE` (`KYC_BACKEND` in the deploy script, the admin by default) calls `setStatus(wallet, status)` or `setStatuses(wallets, status)` with 1 = approved, 2 = declined, 0 = cleared. A status never expires.
- **Claim windows:** a winner has 30 days from the draw (`defaultClaimWindow`, or tiers by prize size with `setClaimWindows`) before a pool creator can `forfeit` the prize, and only while its holder isn't approved. Forfeited and renounced prizes go into the next rollover.
- **Turning it off:** `PoolManager.setCompliance(address(0))` for new pools, `setPoolCompliance(pool, address(0))` for an existing one.

## VRF subscription

- **100 slots, taken only for a draw.** Chainlink allows 100 consumers per subscription. A pool takes a slot when its draw is requested; any number of pools can be open at once. A pool without tickets never takes one.
- **Slots free themselves.** `pickWinners` tells the manager, which releases the pool's slot in the same transaction. The coordinator refuses that while any other request of the subscription is pending; the draw goes through anyway, and a later draw frees the slot, up to 5 per call. `vrfConsumers()` lists the pools holding one, and `releaseVrfConsumer(pool)` frees one by hand.
- **Keep it funded.** Chainlink drops a request that stays unfunded for 24 hours, but the coordinator counts it as pending forever and then refuses to release any slot of that subscription. `minVrfBalance` guards against that: `Deploy.s.sol` sets it to twice what one draw can cost at most, and the admin can change it with `setMinVrfBalance`.
- **If slots can't be released anymore,** draws still work until all 100 are used. Then the admin calls `createVrfSubscription()` and funds the new subscription with LINK. Every later draw uses it, including retries and pools that already exist. The LINK left on the old one can't be withdrawn while its request is pending, so use up its slots first.

## Buying tickets

```solidity
// pools whose pot is in the payment token (USDT tickets, USDT pot): pay in that token, no swap
buyTickets(pool, ticketIds, referrer)

// any pool, paying with any token or native BNB (tokenIn = address(0), msg.value = maxAmountIn).
// the only way into pools whose pot is in another currency, also when paying in the payment token itself
buyTicketsWith(pool, ticketIds, Payment(tokenIn, maxAmountIn, deadline, potPath, feePath), referrer)
```

- **Price:** `ticketPrice × ticketIds.length`, in the pool's `paymentToken`.
- **`buyTicketsWith`** takes up to `maxAmountIn` of `tokenIn`, buys exactly what the purchase owes with it (exact-output swaps), and refunds the rest straight to the buyer. `maxAmountIn` and `deadline` are the buyer's protection, so quote off-chain (for example with the PancakeSwap Quoter) and add a small margin.
- **The buyer picks the swap paths**, for example with PancakeSwap's routing API. A path is packed like the router's `exactInput` path, in the direction of the swap: `tokenIn | fee | token | ... | fee | tokenOut`, starting with WBNB when paying native BNB. `potPath` goes from `tokenIn` to the pot currency, and `feePath` from `tokenIn` to the payment token (only used by pools whose pot is in another currency). Leave a path empty when that part needs no swap.

**Pools whose pot is in another currency** (USDT tickets, BTCB pot):
- **The pot is owed a fixed amount:** the BTCB that the pot's part of the price (the price minus the fee) is worth at the price oracle's Chainlink prices. The protocol is owed its fee in USDT.
- **The buyer's payment buys exactly those two amounts.** A part already in the right token isn't swapped: paying in USDT only buys the BTCB, paying in BTCB only buys the fee's USDT, paying in BNB buys both.
- **The pot always gets its full amount,** whatever the market does during the purchase. No DEX price goes into what it's owed, so a pushed price, or a pool someone planted, only changes what the buyer pays; purchases only stop at the buyer's own `maxAmountIn`.
- **The ticket costs about its nominal price, not exactly:** the fee part is exact, the pot part costs what that BTCB costs on the market right now, including PancakeSwap's trading fee. On a mainnet fork, 2 tickets at 100 USDT cost 200.09 USDT.

**Where the payment goes:**

| Share of the ticket price | Destination |
|---|---|
| `feeBps` | the protocol fee. Out of it, on a buyer's first referred purchase, `referralBps` of the ticket price goes to the referrer, as earnings they claim with `claimReferral(token)`. What's left of the fee, or all of it when no referral is paid, goes to `feeTreasury`. |
| the rest | the pool's pot. In a pool whose pot is in another currency, the pot instead gets the value of this part in that currency at the price oracle (see above). |

Both are in basis points of the ticket price (`10_000` is 100%). `feeBps` is capped at `MAX_PROTOCOL_CUT` (50%), and `referralBps` can't be more than `feeBps`, because the referral is paid out of the fee.

Example with a 100 USDT purchase, `feeBps = 500` and `referralBps = 100`: the fee is 5 USDT, of which the referrer gets 1 USDT and the treasury 4 USDT. The pot gets 95 USDT, with or without a referrer.

**Referrals:**
- **A buyer pays a referral once.** Their first purchase made with a referrer pays that referrer and records them in `referrerOf[buyer]`. After that, none of the buyer's purchases, in any pool, pay a referral, whatever `referrer` is passed; the whole fee goes to the treasury.
- A purchase without a referrer doesn't use up that one referral.
- Any address can be a referrer. It doesn't need to hold a ticket.
- Self-referral is ignored.
- Earnings build up per token and are withdrawn with `claimReferral(token)`, so a referrer who can't receive funds never blocks a purchase.

## Airdrops

A pool creator can give away free tickets with `PoolManager.airdrop(pool, to[], ticketIds[])`.

- **Limited by the money seeded into the pot:** airdropped tickets can be worth as much as the seeded money, counted at the ticket price. A 1 BNB seed with 0.01 BNB tickets allows 100 free tickets. `PoolManager.airdropsLeft(pool)` returns how many are available right now, and `seededPot(pool)` the seeded amount.
- **Every free ticket is backed by seeded money,** the way a bought ticket is backed by its price. A seeded pool can airdrop before its first sale, and seeding more allows more.
- **Ticket sales and rolled-over money add no allowance.** That's the players' money. The manager records both per pool (`soldIntoPot`, `rolledIn`); whatever else is in the pot counts as seeded.
- **Pots in another currency** than the tickets (USDT tickets, BTCB pot) are valued in the ticket's token at the price oracle.
- **Airdropped tickets are ordinary tickets:** they take part in the draw and can win. `Pool` counts them in `ticketsAirdropped`, separately from `ticketsSold`.
- **Same rules as buying:** only while the pool is open, and a taken ticket number is rejected. A batch that would cross the limit reverts as a whole.

## Prices and swaps

Every swap spends the buyer's own money and is an exact-output swap limited by the buyer's `maxAmountIn`, so a buyer can't take value from the pot by moving prices: it only makes their own purchase cost more.

- **What the pot is owed comes from Chainlink, never from a DEX pool.** Anyone can create a PancakeSwap pool, put a few wei in it and set any price, and a thin pool's price, even its time-weighted average, costs next to nothing to hold off-market. Chainlink aggregates many exchanges off-chain, so nothing done on a DEX can move what a pot is owed.
- **Every feed is in USD.** The oracle converts between two tokens through their USD prices, so a depegged stablecoin is valued at its real price, not at 1 USD.
- **A stale price is refused.** Each feed has a `maxAge`, its heartbeat plus a margin. If a feed stops updating, purchases in the pools that need it, and new pools with its token, revert until it updates again; they never use an old price.
- **Feeds lag a little.** A Chainlink feed updates when the price moves past its threshold or its heartbeat runs out, so a ticket can cost slightly more or less than nominal during a fast move. The deviation is far smaller than the protocol fee.
- **Swap paths come from the buyer.** The swapper checks that a path starts at what's paid with and ends at what's bought, the router only swaps in pools of its own factory, and what arrives is checked at the recipient. A path through a bad pool only makes that buyer's purchase cost more or revert.

Native BNB can't be a swap input or output in a pool's configuration; use WBNB. Paying in native BNB through `buyTicketsWith` is supported, because the swapper wraps it.

## Roles and ownership

| Who | Can do |
|---|---|
| `DEFAULT_ADMIN_ROLE` on `PoolManager` | Grant and revoke roles; pass price feeds to `createPool` (also needs `POOL_CREATOR_ROLE`); `setPoolImplementation`, `setSwapper`, `setPriceOracle`, `setFeeTreasury`, `setCompliance`, `setPoolCompliance`, `setClaimWindows`, `setDefaultClaimWindow`, `rescuePoolFunds`, `acceptVrfSubscription`, `createVrfSubscription`, `setMinVrfBalance`, `transferVrfSubscription`. |
| `POOL_CREATOR_ROLE` on `PoolManager` (any number of accounts) | `createPool`, `requestWinners`, `rollover`, `forfeit`, `airdrop`, `releaseVrfConsumer`, `setPoolBaseURI`. |
| Owner of `ChainlinkPriceOracle` | `setFeed(token, feed, maxAge)`, `removeFeed(token)`, `setFeedAdder(manager)` (lets the manager add missing feeds). Every feed must be a Chainlink USD feed; the contract can't check that itself. |
| `KYC_ROLE` on `Compliance` | `setStatus`, `setStatuses`. Granted and revoked by its `DEFAULT_ADMIN_ROLE`. |
| Anyone | Buy tickets, `pickWinners`, `distribute`, `distributeTo`; winners `claim` or `renounce`; referrers `claimReferral`. |

`PoolManager` is the owner of every pool, so owner-only pool functions are reached through the manager.

**Several limits are enforced by the manager, not by the pool:** which pool a rollover can go into, how many tickets can be airdropped, and what `rescuePoolFunds` can take out of a pot (only the seed of an unsold pool, or leftovers once winners are paid and the rest is rolled over). A `Pool` on its own only refuses to release its pot while it has tickets and unpaid winners. These guarantees therefore depend on `PoolManager` staying the owner of its pools, which it always is: it has no function to transfer a pool's ownership.

**`POOL_CREATOR_ROLE` is a trusted role.** It's meant for the protocol's own relayer, which creates and runs pools on a schedule, not for third parties. A creator sets a pool's price and shares and picks where a rollover goes, so whoever holds this key can favour a pool they play in. Keep it separate from the admin key, and revoke it with `revokeRole` if it leaks.

## Deployment

The scripts in [script/](script/) deploy everything. BSC testnet (chain 97) and BNB Chain mainnet (chain 56) are configured in [NetworkConfig.sol](script/NetworkConfig.sol).

**Setup, once:**

```shell
cp .env.example .env                       # set the RPC URLs
cast wallet import deployer --interactive  # keeps the key in an encrypted keystore, not in .env
source .env
```

**The whole deployment in one command:**

```shell
script/deploy.sh bsc_testnet deployer    # network, keystore account
```

[deploy.sh](script/deploy.sh) creates the VRF subscription, reads its real id from the transaction, deploys the contracts and hands the subscription to the manager. It runs the two Forge scripts below one after the other, so it asks for the keystore password twice. `ADMIN`, `FEE_TREASURY`, `KYC_BACKEND` and `VRF_FUND_LINK` work the same as for `Deploy.s.sol`. It needs `python3`.

The steps it runs, if you'd rather do them by hand:

**1. Create a Chainlink VRF subscription** owned by the deployer, either at [vrf.chain.link](https://vrf.chain.link) or with the script:

```shell
forge script script/CreateVrfSubscription.s.sol --rpc-url bsc_testnet --broadcast --account deployer
# the id printed during the simulation is not the real one, read it from the transaction:
cast receipt <tx hash> --rpc-url bsc_testnet --json | jq -r '.logs[0].topics[1]' | cast to-dec
```

The subscription has to exist before the deployment, because its id depends on the block it's created in and is given to the `Pool` implementation.

**2. Deploy:**

```shell
VRF_SUBSCRIPTION_ID=<id> forge script script/Deploy.s.sol --rpc-url bsc_testnet --broadcast --account deployer
```

- **What it does:** deploys the `Pool` implementation, `PancakeV3Swapper`, `ChainlinkPriceOracle` with the price feeds listed in [NetworkConfig.sol](script/NetworkConfig.sol), `Compliance` and `PoolManager`, sets the swapper, the oracle and compliance (KYC on), and hands the subscription to the manager (`requestSubscriptionOwnerTransfer`, then `PoolManager.acceptVrfSubscription`). The manager has to own the subscription to register pools as consumers for their draws.
- **`ADMIN` and `FEE_TREASURY`** default to the deployer. With a different `ADMIN`, the script grants it both manager roles, transfers the price oracle to it, makes it admin of `Compliance`, and removes the roles from the deployer at the end.
- **`KYC_BACKEND`** is the wallet that approves winners. It defaults to `ADMIN`.
- **`VRF_FUND_LINK=<wei>`** also funds the subscription with LINK from the deployer. Draws are paid in LINK, so the subscription needs a balance before the first `requestWinners`. `VRF_MIN_LINK=<wei>` overrides the minimum balance for a draw. On testnet, get LINK from [faucets.chain.link](https://faucets.chain.link).

**3. Create a pool** (the sender needs `POOL_CREATOR_ROLE`):

```shell
POOL_MANAGER=<manager> forge script script/CreatePool.s.sol --rpc-url bsc_testnet --broadcast --account deployer
```

Defaults: a native BNB pool, 0.001 BNB per ticket, prizes 70% / 30%, open for 1 day. `closeTime` has to be in the future and at most 365 days away. There's no minimum duration, so `DURATION=600` gives a 10 minute pool for a quick testnet round, but only a pool with at least 24 hours of sales left can receive a rollover. A pool can have at most 100 prize positions, so the draw fits in one transaction. Price, tokens, shares, difficulties and duration are set with the env vars listed at the top of [CreatePool.s.sol](script/CreatePool.s.sol).

**Pools whose pot is in another currency** need a price feed for both tokens. If the oracle has none for one of them, the script passes it in the `feeds` of `PoolManager.createPool`, which adds the feed and creates the pool in one transaction: the feed in `PAYMENT_TOKEN_FEED` / `POT_CURRENCY_FEED` if given (max age in `..._MAX_AGE`, default 1 hour), otherwise the one [NetworkConfig.sol](script/NetworkConfig.sol) lists for the token. This needs `DEFAULT_ADMIN_ROLE`, because whoever picks a feed decides what every ticket of the pool puts into the pot. It only fills in missing feeds; changing one stays with the oracle's owner. Pools whose pot is in their payment token need no feed, and `createPool` rejects one.

**On mainnet:**
- Set `VRF_COORDINATOR` and `VRF_KEY_HASH` from Chainlink's documentation for BNB Chain and check them on-chain; they aren't hard-coded.
- Make the admin a multisig, and grant `POOL_CREATOR_ROLE` only to accounts you trust with the draw, because retrying a VRF request and rolling over are creator actions.
- Add the tokens you want as pot currencies to the price feeds in [NetworkConfig.sol](script/NetworkConfig.sol), with each feed's proxy address from Chainlink's docs for BNB Chain. Check `description()` and `decimals()` on-chain, and set `maxAge` a little above the feed's heartbeat.

**Addresses, checked on-chain:**

| | BSC testnet | BNB Chain mainnet |
|---|---|---|
| Chainlink VRF v2.5 coordinator | `0xDA3b641D438362C440Ac5458c57e00a712b66700` | from Chainlink's docs |
| VRF key hash | `0x8596b430971ac45bdf6088665b9ad8e8630c9d5049ab54b14dff711bee7c0e26` (50 gwei lane) | from Chainlink's docs |
| PancakeSwap V3 SmartRouter | `0x9a489505a00cE272eAa5e07Dba6491314CaE3796` | `0x13f4EA83D0bd40E75C8222255bc855a974568Dd4` |
| WBNB | `0xae13d989daC2f0dEbFf460aC112a837C89BAa7cd` | `0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c` |
| USDT | `0x337610d27c682E347C9cD60BD4b3b107C9d34dDd` | `0x55d398326f99059fF775485246999027B3197955` |
| Chainlink USDT / USD | `0xEca2605f0BCF2BA5966372C99837b1F182d3D620` (updates daily) | `0xB97Ad0E74fa7d920791E90258A6E2085088b4320` (about every 15 minutes) |
| Chainlink BTC / USD | `0x5741306c21795FdCBb9b265Ea0255F499DFe515C` | `0x264990fbd0A4796A3E3d8E37C4d5F87a3aCa5Ebf` (about every minute) |
| Chainlink ETH / USD | `0x143db3CEEfbdfe5631aDD3E50f7614B6ba708BA7` | `0x9ef1B8c0E4F7dc8bF5719Ea496883DC6401d5b2e` (about every minute) |
| Chainlink BNB / USD | | `0x0567F2323251f0Aab15c8dFb1967E4e8A7D42aeE` (about every 30 seconds) |

## Development

```shell
git submodule update --init --recursive   # forge-std, openzeppelin, chainlink, uniswap v3-core, pancake-v3-contracts
forge build
forge test
```

Solidity 0.8.36 (pinned with `solc_version` in [foundry.toml](foundry.toml)) with the optimizer on. The remappings are in [remappings.txt](remappings.txt), and the same remappings are in [.vscode/settings.json](.vscode/settings.json) for the Solidity extension.

**Fork tests** run against BNB Chain mainnet with the real PancakeSwap contracts and Chainlink feeds. They include the audit's attack (an empty PancakeSwap pool taken over and its price pushed to about 0) and the feed setup of `CreatePool.s.sol`:

```shell
BSC_RPC_URL=<rpc url> BSC_FORK_BLOCK=<block> forge test --match-contract ForkBscTest -vv
```

- `BSC_RPC_URL` defaults to a public node.
- **Public nodes:** leave `BSC_FORK_BLOCK` unset so the tests use the latest block. Public nodes only keep recent state, and BNB Chain's blocks are fast enough that a pinned block ages out during a run ("missing trie node" or "archive requests require a token"). If a run fails with an RPC error such as "block not found", run it again.
- **Pinned blocks:** set `BSC_FORK_BLOCK` only with a private or archive RPC. That's what you need for runs you can repeat exactly.
- CI skips the fork tests (`--no-match-contract ForkBscTest`) because public RPCs are unreliable; run them locally.

## Known limitations
- **No refund if randomness never arrives.** If no VRF answer ever arrives, the pot stays in the pool.
- **A rollover needs a target pool.** The unwon share stays in the finished pool until a pool with the same pot currency exists and someone with the creator role rolls it over.
- **Buying many tickets at once can run out of gas.** There's no limit per transaction, and each ticket costs about 50k gas.
- **Only tokens with a Chainlink feed** can be the payment token or pot currency of a pool whose pot is in another currency. Any token works in a pool whose pot is in its own payment token, because nothing has to be priced there.
- **A stopped feed pauses purchases** in the pools that need it, until it updates again or the oracle's owner sets another feed.
- **PancakeSwap Infinity (V4) isn't supported.** If liquidity moves there, write a new `ISwapper` implementation and switch to it with `setSwapper`. Pricing doesn't depend on the DEX, so nothing else changes.
