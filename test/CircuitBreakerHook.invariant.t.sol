// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTestNoChecks} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTestNoChecks.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {ForgeTest} from "./utils/ForgeTest.sol";
import {CircuitBreakerHook} from "src/hooks/CircuitBreakerHook.sol";

/**
 * @notice Drives a real pool through random swaps, liquidity changes and time jumps, and checks every step against an
 * independent model of the breaker: when the reference must roll, when a swap must halt the pool and for how long, and
 * that nothing other than a breaching swap ever moves the halt.
 */
contract CircuitBreakerHandler is Test {
    using StateLibrary for IPoolManager;

    CircuitBreakerHook internal immutable hook;
    IPoolManager internal immutable manager;
    PoolSwapTest internal immutable swapRouter;
    /// @dev The no-checks router, because the checked one asserts that every add pays in and every removal pays out,
    /// which a position collecting accrued fees, or removing dust that rounds to zero, legitimately violates.
    PoolModifyLiquidityTestNoChecks internal immutable liquidityRouter;
    PoolKey internal key;
    PoolId internal immutable id;

    uint24 internal immutable maxTickMove;
    uint32 internal immutable window;
    uint32 internal immutable cooldown;

    int24 internal constant LOWER = -12000;
    int24 internal constant UPPER = 12000;
    bytes32 internal constant SALT = bytes32(uint256(0xC1C1));

    /// @notice Liquidity this handler holds in its own position.
    uint256 public ownLiquidity;

    // Ghost counters. Every one named as a violation must stay zero.
    uint256 public swapsLandedDuringHalt;
    uint256 public swapsRejectedWhileOpen;
    uint256 public removalsBlocked;
    uint256 public referenceMismatches;
    uint256 public haltMismatches;
    uint256 public haltMovedOutsideASwap;
    uint256 public haltRegressions;

    // Coverage counters, so a run that never exercised the breaker is visible.
    uint256 public swapsLanded;
    uint256 public swapsRejectedDuringHalt;
    uint256 public trips;
    uint256 public removalsDuringHalt;

    uint64 public highestHaltedUntil;

    constructor(
        CircuitBreakerHook hook_,
        IPoolManager manager_,
        PoolSwapTest swapRouter_,
        PoolModifyLiquidityTestNoChecks liquidityRouter_,
        PoolKey memory key_
    ) {
        hook = hook_;
        manager = manager_;
        swapRouter = swapRouter_;
        liquidityRouter = liquidityRouter_;
        key = key_;
        id = key_.toId();
        (maxTickMove, window, cooldown) = hook_.configOf(id);

        address[2] memory tokens = [Currency.unwrap(key_.currency0), Currency.unwrap(key_.currency1)];
        for (uint256 i = 0; i < 2; i++) {
            MockERC20(tokens[i]).mint(address(this), 1e30);
            MockERC20(tokens[i]).approve(address(swapRouter_), type(uint256).max);
            MockERC20(tokens[i]).approve(address(liquidityRouter_), type(uint256).max);
        }
    }

    function swap(bool zeroForOne, uint256 amountSeed) external {
        uint256 amount = bound(amountSeed, 1e13, 2e18);
        bool haltedBefore = hook.isHalted(id);
        uint64 untilBefore = hook.haltedUntil(id);
        (int24 refTickBefore, uint64 refAtBefore) = hook.referenceOf(id);
        (, int24 tickBefore,,) = manager.getSlot0(id);

        try swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amount),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            swapsLanded++;
            if (haltedBefore) swapsLandedDuringHalt++;

            // The reference rolls to the pre-swap price exactly when a full window has passed since it was taken.
            (int24 expectedRefTick, uint64 expectedRefAt) = block.timestamp - refAtBefore >= window
                ? (tickBefore, uint64(block.timestamp))
                : (refTickBefore, refAtBefore);
            (int24 refTick, uint64 refAt) = hook.referenceOf(id);
            if (refTick != expectedRefTick || refAt != expectedRefAt) referenceMismatches++;

            // A swap that ends beyond the limit halts for exactly the cooldown; any other swap leaves the halt alone.
            (, int24 tickAfter,,) = manager.getSlot0(id);
            uint256 move = uint256(int256(tickAfter > refTick ? tickAfter - refTick : refTick - tickAfter));
            uint64 untilAfter = hook.haltedUntil(id);
            if (move > maxTickMove) {
                trips++;
                if (untilAfter != uint64(block.timestamp) + cooldown) haltMismatches++;
            } else if (untilAfter != untilBefore) {
                haltMismatches++;
            }
        } catch {
            if (haltedBefore) swapsRejectedDuringHalt++;
            else swapsRejectedWhileOpen++;
            if (hook.haltedUntil(id) != untilBefore) haltMismatches++;
        }
        _trackHalt();
    }

    function addLiquidity(uint256 amountSeed) external {
        uint256 amount = bound(amountSeed, 1e15, 5e18);
        uint64 untilBefore = hook.haltedUntil(id);
        liquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(LOWER, UPPER, int256(amount), SALT), "");
        ownLiquidity += amount;
        if (hook.haltedUntil(id) != untilBefore) haltMovedOutsideASwap++;
        _trackHalt();
    }

    function removeLiquidity(uint256 amountSeed) external {
        if (ownLiquidity == 0) return;
        uint256 amount = bound(amountSeed, 1, ownLiquidity);
        bool halted = hook.isHalted(id);
        uint64 untilBefore = hook.haltedUntil(id);
        try liquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(LOWER, UPPER, -int256(amount), SALT), "") {
            ownLiquidity -= amount;
            if (halted) removalsDuringHalt++;
        } catch {
            removalsBlocked++;
        }
        if (hook.haltedUntil(id) != untilBefore) haltMovedOutsideASwap++;
        _trackHalt();
    }

    function warp(uint256 secondsSeed) external {
        uint64 untilBefore = hook.haltedUntil(id);
        vm.warp(block.timestamp + bound(secondsSeed, 1, uint256(cooldown) * 2));
        if (hook.haltedUntil(id) != untilBefore) haltMovedOutsideASwap++;
        _trackHalt();
    }

    function _trackHalt() private {
        uint64 until = hook.haltedUntil(id);
        if (until < highestHaltedUntil) haltRegressions++;
        else highestHaltedUntil = until;
    }
}

contract CircuitBreakerHookInvariantTest is ForgeTest {
    CircuitBreakerHook internal hook;
    CircuitBreakerHandler internal handler;
    PoolKey internal poolKey;
    PoolId internal poolId;

    uint24 internal constant MAX_TICK_MOVE = 100;
    uint32 internal constant WINDOW = 60;
    uint32 internal constant COOLDOWN = 300;

    function setUp() public {
        setUpForge();

        hook = CircuitBreakerHook(
            deployHookTo(
                "src/hooks/CircuitBreakerHook.sol:CircuitBreakerHook",
                uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG),
                abi.encode(address(manager))
            )
        );

        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        poolId = poolKey.toId();
        hook.configure(poolKey, CircuitBreakerHook.Config(MAX_TICK_MOVE, WINDOW, COOLDOWN));
        manager.initialize(poolKey, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            poolKey, ModifyLiquidityParams(-12000, 12000, 1e19, bytes32(0)), ZERO_BYTES
        );

        handler =
            new CircuitBreakerHandler(hook, manager, swapRouter, new PoolModifyLiquidityTestNoChecks(manager), poolKey);
        targetContract(address(handler));
    }

    /// @notice No swap ever completes while the pool is halted.
    function invariant_noSwapLandsDuringAHalt() public view {
        assertEq(handler.swapsLandedDuringHalt(), 0);
    }

    /// @notice The breaker never blocks a swap on a pool that is not halted.
    function invariant_anOpenPoolNeverRejectsASwap() public view {
        assertEq(handler.swapsRejectedWhileOpen(), 0);
    }

    /// @notice Liquidity can always leave, halted or not.
    function invariant_liquidityCanAlwaysLeave() public view {
        assertEq(handler.removalsBlocked(), 0);
    }

    /// @notice The reference price rolls exactly when, and only when, a full window has elapsed before a swap.
    function invariant_referenceRollsOnlyOnSchedule() public view {
        assertEq(handler.referenceMismatches(), 0);
        (, uint64 at) = hook.referenceOf(poolId);
        assertLe(at, block.timestamp, "a reference from the future");
    }

    /// @notice A breaching swap halts for exactly the cooldown, and nothing else ever sets, extends or shortens a halt.
    function invariant_onlyABreachingSwapMovesTheHalt() public view {
        assertEq(handler.haltMismatches(), 0, "halt disagrees with the model");
        assertEq(handler.haltMovedOutsideASwap(), 0, "halt moved without a swap");
        assertEq(handler.haltRegressions(), 0, "halt moved backwards");
        assertLe(hook.haltedUntil(poolId), block.timestamp + COOLDOWN, "a halt longer than one cooldown");
    }

    /// @notice A run that never tripped the breaker proves nothing, so require the interesting paths were reached.
    function afterInvariant() public view {
        assertGt(handler.swapsLanded(), 0, "no swap landed");
        assertGt(handler.trips(), 0, "the breaker never tripped");
    }
}
