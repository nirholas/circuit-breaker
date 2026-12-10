# Integrating CircuitBreaker

## From Solidity

The hook's constructor takes the chain's v4 `PoolManager`; the contract must sit at an address with the `0x10c0` permission bits (see [deploying](deploying.md)).

```solidity
import {CircuitBreakerHook} from "circuit-breaker/src/hooks/CircuitBreakerHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

PoolKey memory key = PoolKey({
    currency0: currencyA,          // must sort below currency1
    currency1: currencyB,
    fee: 3000,
    tickSpacing: 60,
    hooks: IHooks(address(hook))
});

// configure and initialize in the same transaction: configure is only locked by initialization
hook.configure(key, CircuitBreakerHook.Config({ maxTickMove: 500, windowSeconds: 3_600, cooldownSeconds: 3_600 }));
poolManager.initialize(key, startingSqrtPriceX96);
```

## Identifying the hook from an address

Any caller holding only a hook address can find out what it is, without a registry:

```solidity
IHookMetadata(hookAddress).hookName();   // "CircuitBreaker"
IHookMetadata(hookAddress).specURI();    // points at hook.json
```

The permission bits are in the address itself: the low fourteen bits of the hook address are the callbacks it implements, so a caller can read them with no call at all.

## Things that will bite you

- **Configure before you initialize.** The parameters are fixed for the pool's lifetime, and a pool the hook was never configured for cannot be created at all.
- **Anyone can configure a key that has no pool yet, and the last call wins.** Until the pool is initialized, `configure` can be called again by anyone. Configure and initialize in one transaction. If someone configured your key with terms you did not want, pick a different `tickSpacing` and configure that instead. It is a different pool id and it costs them their gas.
- **Keep `cooldownSeconds` at least `windowSeconds`.** The reference only rolls when a swap arrives after the window, so a shorter cooldown lets the halt lift while the pool is still beyond the limit from the old reference, and the first swap back halts it again.
- **Deterministic addresses are not deployments.** An address published before a deploy is where the hook *will* be. There is no code at it until the deploy runs.

More at https://circuit-breaker-1bp.pages.dev.
