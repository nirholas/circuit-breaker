# AGENTS.md

Notes for AI coding agents working in this repository. Everything here comes from the files in the tree.

## What this repository is

CircuitBreaker is a Uniswap v4 hook (Solidity 0.8.26, Foundry, EVM `cancun`). It claims `afterInitialize`, `beforeSwap` and `afterSwap` (address mask `0x10c0`), keeps a reference tick per pool, and after a swap that ends more than `maxTickMove` ticks from it, reverts later swaps with `PoolHalted` for `cooldownSeconds`. It never touches the fee, never blocks liquidity, has no owner and holds no funds. It is unaudited.

## Layout

- `src/hooks/CircuitBreakerHook.sol`: the hook. The NatSpec holds the summary, prior art and limitation that feed `hook.json` and the site.
- `src/base/`: `ForgeHook` (OpenZeppelin `BaseHook` plus metadata), `PoolConfigurable` (permissionless per-pool configuration, locked by pool initialization), `ForgeMetadata`.
- `src/libraries/`: `Chains` (v4 `PoolManager` address per chain id).
- `src/demo/` and `script/DeployLocal.s.sol`: faucet tokens, a router and a local-chain deploy for the site's demo.
- `test/CircuitBreakerHook.t.sol`: unit tests against a real `PoolManager`. `test/utils/ForgeTest.sol` is the shared harness.
- `test/CircuitBreakerHook.invariant.t.sol`: stateful invariant suite. A handler drives random swaps, liquidity changes and time jumps, and checks each step against a model of the reference roll and the halt.
- `script/Deploy.s.sol`: mines a CREATE2 salt and deploys.
- `hook.json`: generated manifest (permissions, errors, deployments). `specURI()` points at its published copy.
- `web/`: static site. `web/src/index.html` is the source, `web/build.mjs` writes `web/dist` (gitignored).
- `docs/`: `deploying.md`, `integrating.md`. `lib/`: git submodules.

## Commands

```bash
git clone --recurse-submodules https://github.com/nirholas/circuit-breaker
forge build
forge test            # 13 unit tests plus a 5-invariant stateful suite
node web/build.mjs    # builds web/dist, no npm install needed
```

There is no npm install step: `package.json` only names scripts that call `forge` and `node`.

## Rules

- A change to a permission flag changes the required address bits (`0x10c0`). Update `Deploy.s.sol` `FLAGS`, the test's `deployHookTo` flags, `hook.json` and the README together.
- `configure` is locked by pool initialization only, so a second call before `initialize` overwrites the first. Do not describe it as one-shot.
- The halt is set in `afterSwap`, so the breaching swap completes. Do not describe it as a price cap.
- The reference rolls in `beforeSwap` only, so keep `cooldownSeconds` at least `windowSeconds` in examples.
- Do not describe the hook as deployed, audited or production-ready. The addresses in `hook.json` marked `deterministic` have no code at them.
- Never commit `.env` or a private key. `PRIVATE_KEY` and `RPC_URL` come from the environment.
- Do not add GitHub Actions workflows.
- Commit messages follow `type(scope): what changed and why`.

## Where to raise things

- Bugs and ideas: https://github.com/nirholas/circuit-breaker/issues
- Security issues: https://github.com/nirholas/circuit-breaker/security/advisories/new, never a public issue.
