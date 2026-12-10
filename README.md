# CircuitBreaker

CircuitBreaker is a Uniswap v4 hook that halts a pool's swaps for a cooldown after the price has moved further than the pool allows within one window, while liquidity providers can still withdraw. It is unaudited.

- **Site:** https://circuit-breaker-1bp.pages.dev
- **Catalogue:** https://hookforge.pages.dev
- **Contract:** [`src/hooks/CircuitBreakerHook.sol`](src/hooks/CircuitBreakerHook.sol)
- **Licence:** Apache-2.0

## What it does

| | |
| --- | --- |
| Callbacks | `afterInitialize`, `beforeSwap`, `afterSwap` (3 of 14, address mask `0x10c0`) |
| Trigger | After a swap, the distance in ticks between the pool's tick and a reference tick is above `maxTickMove` |
| Reference tick | Taken at pool initialization, then rolled to the current tick by the first swap after it is `windowSeconds` old |
| Response | Swaps revert with `PoolHalted(until)` until `block.timestamp` reaches `until`, which is the time of the breaching swap plus `cooldownSeconds`. The breaching swap itself completes |
| Liquidity | Never blocked. Adding and removing liquidity work during a halt |
| Fee | Not touched. The pool keeps whatever fee its key sets, and the hook returns no fee override |
| Where value goes | Nowhere. The hook has no payable function and takes no balance delta, so it holds no funds |
| Pools served | Any number of pools, each with its own `maxTickMove`, `windowSeconds` and `cooldownSeconds` |
| Admin | None. No owner, no pause key, no upgrade path. Anyone may call `configure` for a pool that is not initialized yet |
| Constructor | `CircuitBreakerHook(IPoolManager poolManager)` |

## How it works

Every venue outside crypto stops trading after a limit move, for a reason that has nothing to do with paternalism: a violent move is usually either an error or an attack, and the cheapest defence against both is to stop, let information arrive, and start again. On-chain the same event is normally handled by a governance multisig that pauses a contract minutes after it mattered. This hook makes the rule mechanical and local to one pool.

It keeps a reference tick, refreshed at most once per `windowSeconds`. After every swap it compares the new tick to that reference. If the pool moved further than `maxTickMove`, swapping halts for `cooldownSeconds` and then resumes on its own. There is no admin, no pause key and no way for anyone, including the deployer, to extend a halt that has expired.

The design decision worth stating: the swap that breaches the limit is allowed to complete. Reverting it instead would turn the hook into a price cap, and a price cap on an AMM is a strictly worse instrument than a halt. It cannot be enforced (the same move arrives as several smaller swaps), it strands the pool at a price the market has left, and it guarantees that the arbitrage against the pool stays open and profitable for as long as the cap holds. Halting after the fact gives up the last swap and buys the thing that actually matters, which is time.

Liquidity operations are never blocked. A provider can withdraw during a halt, which is the property that makes this safe to use: the worst case for someone caught in a halted pool is that they exit rather than trade.

One tick is one basis point to within rounding (price changes by a factor of 1.0001 per tick), so `maxTickMove = 500` is a move of about five percent.

Three things follow from the code and are worth knowing before you pick parameters:

- **The reference only rolls when a swap arrives.** `windowSeconds` is an age limit, not a timer. A pool that sits idle keeps its old reference until the next swap, which rolls it to the current price before the swap is measured.
- **Keep `cooldownSeconds` at least `windowSeconds`.** If the cooldown is shorter, the reference has not rolled when the halt lifts, the pool is still beyond `maxTickMove` from it, and the first swap back trips the halt again. A test pins this.
- **Only the tick at the end of a swap is measured.** The hook compares where the swap ended with the reference. A move that nets out inside the limit is not caught, and a slow drift that is walked one window at a time never trips (a test pins that too).

## Prior art

Pause-guardian patterns are everywhere and oracle-deviation checks exist as hooks. An autonomous, self-clearing, per-pool halt with no privileged role and no oracle does not.

## Where it does not help

A halt is a blunt instrument: it stops honest trading as well as the attack, and it leaves the pool arbitrageable the moment it lifts. It is the right trade only where the alternative is a pool drained at a price nobody would have quoted.

It also hands a lever to anyone with enough capital: a swap large enough to move the pool past `maxTickMove` halts it for everyone, and the person who made that swap pays only its price impact and fee. The contract has no check on who swaps.

## Using it

Deploy the hook with the chain's v4 `PoolManager` as its only constructor argument (see [Deploy](#deploy); the address needs the `0x10c0` bits, so the deploy script mines a CREATE2 salt). Uniswap v4 removed `hookData` from `initialize`, so per-pool parameters arrive out of band: call `configure` for a pool key whose pool does not exist yet, then initialize. Once the pool exists its parameters can no longer change, and a pool initialized without a configuration reverts with `PoolNotConfigured`.

```solidity
hook.configure(
    key,
    CircuitBreakerHook.Config({
        maxTickMove: 500,        // about 5% from the reference
        windowSeconds: 3_600,    // reference refreshed once it is an hour old
        cooldownSeconds: 3_600   // halted for an hour after a breach
    })
);

poolManager.initialize(key, startingSqrtPriceX96);
```

`configure` is not locked by the first call, only by initialization: until the pool exists, anyone can call it again and overwrite the terms. Configure and initialize in the same transaction, from a script or a multicall, so nobody can slip in between. It reverts with `InvalidConfig` if any of the three values is zero.

`script/DeployLocal.s.sol` brings up a throwaway `PoolManager`, two faucet tokens, a router and a pool configured with `maxTickMove` 200, `windowSeconds` 300 and `cooldownSeconds` 900 on a local anvil node, which is what the "Try it" section of the site drives.

### Parameters

| Parameter | Type | Units |
| --- | --- | --- |
| `maxTickMove` | `uint24` | ticks, about one basis point each, non-zero |
| `windowSeconds` | `uint32` | seconds, non-zero |
| `cooldownSeconds` | `uint32` | seconds, non-zero |

Read state with `isHalted(id)`, `haltedUntil(id)`, `moveFromReference(id)`, `referenceOf(id)` and `configOf(id)`. The hook emits `PoolConfigured`, `ReferenceRolled` and `Tripped(id, referenceTick, tick, until)`.

## FAQ

### What is CircuitBreaker?

A Uniswap v4 hook that gives a pool a trading halt. If the price moves further than a limit you set within one window, swaps stop for a cooldown and then resume on their own.

### What happens when the limit is breached?

The swap that crosses the limit completes. The hook then records `haltedUntil = now + cooldownSeconds` and emits `Tripped`. Every swap after that reverts with `PoolHalted(until)` until the time passes. Nobody has to unpause anything.

### Can liquidity providers still withdraw during a halt?

Yes. The hook does not claim any liquidity callback, so adding and removing liquidity are never blocked. A test removes liquidity from a halted pool.

### How is the price move measured?

In ticks, between the pool's current tick and a reference tick. The reference is the tick at initialization, and the first swap after it is `windowSeconds` old replaces it with the current tick. One tick is about one basis point, so 500 ticks is about 5%.

### How should I choose the three parameters?

Set `maxTickMove` to a move you would rather stop than serve, and `windowSeconds` to the period over which that move is abnormal. Keep `cooldownSeconds` at least `windowSeconds`, otherwise the first swap after the halt is measured against the old reference and can halt the pool again. All three must be non-zero.

### Can someone halt my pool on purpose?

Yes, by paying for a swap big enough to move the price past `maxTickMove`. The contract does not look at who swaps. The cost to them is that swap's price impact and fee, and the halt lifts after `cooldownSeconds`.

### Can the parameters be changed after launch?

No. Once the pool is initialized they are fixed. Before that, anyone can call `configure` for the pool key and the last call wins, so configure and initialize in one transaction.

### Does it change the swap fee or take a cut?

No. It returns no fee override and no balance delta, so the pool's fee is whatever the pool key says and the hook never holds tokens.

### Which chains does it work on, and is it audited?

Any chain with a Uniswap v4 `PoolManager`. [`src/libraries/Chains.sol`](src/libraries/Chains.sol) lists the `PoolManager` for 18 chains and the deploy script picks it from `block.chainid`. The `deterministic` addresses in [`hook.json`](hook.json) are mined CREATE2 results with no code at them: nothing here is deployed. No third party has audited the contract. It is built on OpenZeppelin's hook base and tested against a real `PoolManager`, which is not an audit.

## What it reverts with

| Error | Meaning |
| --- | --- |
| `InvalidConfig()` | `maxTickMove`, `windowSeconds` and `cooldownSeconds` must all be non-zero. |
| `PoolAlreadyInitialized()` | The pool already exists, so its configuration is final. |
| `PoolHalted(uint64)` | Swapping is halted until `until`. Liquidity may still be added or removed. |
| `PoolNotConfigured()` | The pool was initialized without a configuration for this hook. |

## The callbacks it claims

Uniswap v4 reads a hook's permissions from the low fourteen bits of its own address, which is why deploying one means mining a CREATE2 salt. This hook claims 3 of the fourteen:

- `afterInitialize`
- `beforeSwap`
- `afterSwap`

Mask: `0x10c0`, so every deployment of this hook has an address ending in those bits.

## It says what it is, on-chain

Every hook in this family implements `IHookMetadata`: four view functions that let an indexer, a wallet, a router or an agent identify a hook from its address alone, with no registry in the loop.

```bash
cast call $HOOK "hookName()(string)"    # CircuitBreaker
cast call $HOOK "hookVersion()(string)" # 1.0.0
cast call $HOOK "specURI()(string)"     # the machine-readable manifest
cast call $HOOK "hookTags()(string[])"  # risk, circuit-breaker, oracle-free, no-admin
```

The manifest this repository ships as [`hook.json`](hook.json) is what `specURI()` points at.

## Build and test

```bash
git clone --recurse-submodules https://github.com/nirholas/circuit-breaker
cd circuit-breaker
forge build
forge test
```

`forge test` runs the unit tests in [`test/CircuitBreakerHook.t.sol`](test/CircuitBreakerHook.t.sol) and a stateful invariant suite in [`test/CircuitBreakerHook.invariant.t.sol`](test/CircuitBreakerHook.invariant.t.sol). The suite drives random swaps, liquidity changes and time jumps through a real `PoolManager` and checks that no swap lands during a halt, an open pool never rejects a swap, liquidity can always leave, the reference rolls exactly on schedule, and only a breaching swap sets a halt, for exactly `cooldownSeconds`.

Foundry 1.7 or newer, Solidity 0.8.26, EVM version `cancun` (Uniswap v4 requires transient storage).

## Deploy

```bash
# Dry run: mines the salt and prints the address without sending anything.
forge script script/Deploy.s.sol --rpc-url $RPC_URL

# For real.
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
```

Needs a funded deployer on the target chain: `PRIVATE_KEY` in the environment, or `--account` / `--ledger`. See [`docs/deploying.md`](docs/deploying.md).

## Status

**Unaudited.** Built on OpenZeppelin's hook bases and tested against a real `PoolManager`. No third party has reviewed this code. Read "where it does not help" above before putting money behind it.

Not affiliated with Uniswap Labs.

<!-- three.ws:growth -->
## Built for AI agents too

Coding agents and LLM tooling can read this repo directly: [AGENTS.md](./AGENTS.md), [llms.txt](./llms.txt), [llms-full.txt](./llms-full.txt). Point an agent at `https://github.com/nirholas/circuit-breaker` and it has the context it needs.

## More from the same author

- [All repositories by nirholas](https://github.com/nirholas/nirholas#readme): the full catalog, grouped by topic
- [three.ws](https://three.ws): the platform for 3D AI agents with Solana wallets, a skill marketplace and x402 payments
- Questions or ideas: [open an issue](https://github.com/nirholas/circuit-breaker/issues) or [start a discussion](https://github.com/nirholas/circuit-breaker/discussions)

<!-- /three.ws:growth -->

<!-- nirholas:watermark -->

---

<p align="center">
  Built by <a href="https://github.com/nirholas"><b>nirholas</b></a> · <a href="https://x.com/nichxbt">@nichxbt</a> · <a href="https://github.com/nirholas">github.com/nirholas</a>
</p>

<!-- /nirholas:watermark -->
