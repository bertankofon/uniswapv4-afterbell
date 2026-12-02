// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "v4-core/src/libraries/TransientStateLibrary.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta, toBalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/src/types/BeforeSwapDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";

import {IAfterbellOracle} from "./interfaces/IAfterbellOracle.sol";
import {AfterbellConfig} from "./AfterbellConfig.sol";
import {AfterbellShares} from "./AfterbellShares.sol";
import {AfterbellMath} from "./AfterbellMath.sol";
import {Session, SessionLib} from "./libraries/SessionLib.sol";
import {OraclePriceLib} from "./libraries/OraclePriceLib.sol";

/// @title AfterbellHook
/// @notice Session-aware, curator-managed liquidity for a tokenized-equity pool.
///
/// One hook instance manages exactly one pool and is also that pool's vault: LPs deposit both tokens and receive
/// ERC20 shares ({AfterbellShares}, deployed by the hook); the hook owns every position in the pool. Outside callers cannot add or remove liquidity.
///
/// On every swap (and on a permissionless `poke`) the hook reads the oracle and decides the market session. When the
/// session changes or the oracle has drifted away from the current range, it:
///   1. removes its liquidity, which leaves the pool empty,
///   2. moves the pool price to the oracle price with a zero-cost swap (nothing to trade against in an empty pool),
///   3. re-adds a main range centred on the oracle price, sized for the session,
///   4. puts whatever token is left over into a one-sided "limit" range just beyond the price.
/// Because this runs inside `beforeSwap`, a trader who arrives after a price gap (overnight move, weekend, halt)
/// trades against liquidity that is already at the new price, instead of picking off the old quotes.
contract AfterbellHook is BaseHook, AfterbellConfig, IUnlockCallback {
    using LPFeeLibrary for uint24;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using CurrencySettler for Currency;
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Types, errors, events
    // ---------------------------------------------------------------------

    /// @notice What the hook knows about the market at this moment.
    struct Snapshot {
        Session session; // effective session, REOPEN included
        Session market; // session from the oracle and halt flag, never REOPEN
        uint256 price; // 18-decimal quote per stock; 0 when HALTED
        uint256 spreadBps; // quoted bid/ask spread
        uint160 sqrtPriceX96; // oracle price in pool units
        int24 tick; // tick of sqrtPriceX96
        uint64 until; // end of the current reopen window
    }

    /// @notice A range the hook holds liquidity in. Its liquidity is read from the PoolManager.
    struct Range {
        int24 lower;
        int24 upper;
    }

    enum Action {
        POKE,
        DEPOSIT,
        WITHDRAW,
        COLLECT
    }

    error MustUseDynamicFee();
    error PoolAlreadyBound();
    error PoolNotBound();
    error NotPoolInitializer();
    error InvalidPoolTokens();
    error ExternalLiquidityNotAllowed();
    error TradingHalted();
    error SessionDisabled(Session session);
    error PriceDeviation(int24 poolTick, int24 oracleTick);
    error ZeroShares();
    error AlreadyInitialized();
    error NotInitialized();
    error Slippage();

    event PoolBound(PoolId indexed poolId, bool stockIsCurrency0);
    event SessionChanged(Session from, Session to);
    event ReopenStarted(uint64 until);
    event PriceMoved(uint160 fromSqrtPriceX96, uint160 toSqrtPriceX96);
    event Rebalanced(
        Session indexed session, int24 tick, int24 baseLower, int24 baseUpper, int24 limitLower, int24 limitUpper
    );
    event Deposit(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdraw(address indexed owner, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event CuratorFeesClaimed(address indexed to, uint256 amount0, uint256 amount1);

    // ---------------------------------------------------------------------
    // Constants & immutables
    // ---------------------------------------------------------------------

    bytes32 internal constant BASE_SALT = bytes32(0);
    bytes32 internal constant LIMIT_SALT = bytes32(uint256(1));

    /// @dev Burned on the first deposit so the share price can never be reset from an empty vault.
    uint256 public constant MIN_SHARES = 1000;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    IAfterbellOracle public immutable oracle;
    /// @notice The vault's share token. Only this hook mints and burns it.
    AfterbellShares public immutable shares;
    /// @notice Stateless price and liquidity math, kept out of the hook for code size.
    AfterbellMath public immutable math;
    /// @notice The tokenized stock. The other pool token is the quote token.
    address public immutable stockToken;

    // ---------------------------------------------------------------------
    // State
    // ---------------------------------------------------------------------

    PoolKey public poolKey;
    bool public isBound;
    bool public stockIsCurrency0;
    uint8 internal _decimals0;
    uint8 internal _decimals1;

    Range public baseRange;
    Range public limitRange;

    /// @notice Market session seen at the last observation. Used to detect reopenings.
    Session public lastMarketSession;
    /// @notice Session the current ranges were built for.
    Session public positionSession;
    /// @notice Oracle tick the current ranges were centred on.
    int24 public anchorTick;
    /// @notice End of the current reopen window (0 when none).
    uint64 public reopenUntil;
    /// @notice When the hook last observed the market in a call that went through.
    uint64 public lastObservedAt;
    uint64 internal _lastRebalanceBlock;

    /// @notice Performance fees owed to the curator. Held by the hook but not part of the vault: share math and
    /// rebalances never use them.
    uint128 public curatorFees0;
    uint128 public curatorFees1;

    constructor(IPoolManager _poolManager, IAfterbellOracle _oracle, address _stockToken, address _venue)
        BaseHook(_poolManager)
        AfterbellConfig(_venue)
    {
        oracle = _oracle;
        shares = new AfterbellShares();
        math = new AfterbellMath();
        stockToken = _stockToken;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ---------------------------------------------------------------------
    // Hook callbacks
    // ---------------------------------------------------------------------

    /// @dev Only the venue can create the pool, so nobody can bind the hook to the wrong pair first. The fee must be
    /// set per swap, so a static-fee pool is refused. One pool per hook: the vault's shares describe one position.
    function _beforeInitialize(address sender, PoolKey calldata key, uint160) internal override returns (bytes4) {
        if (sender != venue) revert NotPoolInitializer();
        if (!key.fee.isDynamicFee()) revert MustUseDynamicFee();
        if (isBound) revert PoolAlreadyBound();

        address t0 = Currency.unwrap(key.currency0);
        address t1 = Currency.unwrap(key.currency1);
        if (t0 == address(0) || (t0 != stockToken && t1 != stockToken)) revert InvalidPoolTokens();

        poolKey = key;
        isBound = true;
        stockIsCurrency0 = t0 == stockToken;
        _decimals0 = IERC20Metadata(t0).decimals();
        _decimals1 = IERC20Metadata(t1).decimals();
        // Start as if coming back from a halt, so the first open session begins with a reopen window.
        lastMarketSession = Session.HALTED;

        emit PoolBound(key.toId(), stockIsCurrency0);
        return this.beforeInitialize.selector;
    }

    /// @dev The PoolManager skips a hook's callbacks when the hook itself modifies liquidity (Hooks.sol, `noSelfCall`),
    /// so this only ever blocks outsiders.
    function _beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert ExternalLiquidityNotAllowed();
    }

    function _beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert ExternalLiquidityNotAllowed();
    }

    /// @dev Every swap: take the signed report the trader brought (if any), read the market, refuse to trade when
    /// halted or disabled, move liquidity if the market moved, then price this swap for the session.
    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata hookData)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        // With a pull-based oracle (Chainlink Data Streams) the trader can attach the latest signed report, so the
        // range is re-centred on a price that is fresh at this very block, before the trade executes.
        if (hookData.length != 0) oracle.update(hookData);
        Snapshot memory s = _observe();
        if (s.session == Session.HALTED) revert TradingHalted();
        if (!_tradingEnabled(s)) revert SessionDisabled(s.session);

        if (_needsRebalance(s)) _rebalance(key, s);

        return
            (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, _swapFee(s) | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    // ---------------------------------------------------------------------
    // Vault: deposit / withdraw / poke
    // ---------------------------------------------------------------------

    /// @notice First deposit. Sets the share price; MIN_SHARES are burned.
    /// @dev Send the two tokens roughly in the ratio the main range needs at the oracle price; any surplus waits in
    /// the one-sided limit range until trades rebalance it.
    function depositInitial(uint256 amount0, uint256 amount1, address to) external returns (uint256 minted) {
        _checkLP();
        if (!isBound) revert PoolNotBound();
        if (shares.totalSupply() != 0) revert AlreadyInitialized();

        uint256 total = math.sqrt(amount0 * amount1);
        if (total <= MIN_SHARES) revert ZeroShares();
        minted = total - MIN_SHARES;

        IERC20(Currency.unwrap(poolKey.currency0)).safeTransferFrom(msg.sender, address(this), amount0);
        IERC20(Currency.unwrap(poolKey.currency1)).safeTransferFrom(msg.sender, address(this), amount1);
        shares.mint(DEAD, MIN_SHARES);
        shares.mint(to, minted);
        emit Deposit(msg.sender, to, minted, amount0, amount1);

        poolManager.unlock(abi.encode(Action.POKE, bytes("")));
    }

    /// @notice Buys `shares` by paying the same fraction of everything the vault holds, in kind.
    /// @dev No price is used to value the deposit (the Gamma 2024 lesson). Every amount is rounded up against the
    /// depositor (the Bunni 2025 lesson).
    function deposit(uint256 amount, uint256 max0, uint256 max1, address to)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        _checkLP();
        if (amount == 0) revert ZeroShares();
        if (shares.totalSupply() == 0) revert NotInitialized();

        bytes memory result = poolManager.unlock(abi.encode(Action.DEPOSIT, abi.encode(msg.sender, amount, max0, max1)));
        (amount0, amount1) = abi.decode(result, (uint256, uint256));

        shares.mint(to, amount);
        emit Deposit(msg.sender, to, amount, amount0, amount1);
    }

    /// @notice Burns `shares` for the same fraction of everything the vault holds, in kind. Open in every session,
    /// halts included: LPs can always leave.
    function withdraw(uint256 amount, uint256 min0, uint256 min1, address to)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        if (amount == 0) revert ZeroShares();
        bytes memory result =
            poolManager.unlock(abi.encode(Action.WITHDRAW, abi.encode(msg.sender, amount, min0, min1, to)));
        (amount0, amount1) = abi.decode(result, (uint256, uint256));
        emit Withdraw(msg.sender, to, amount, amount0, amount1);
    }

    /// @notice Permissionless: lets a keeper apply session changes without waiting for a swap (for example, pull
    /// liquidity at a halt or move it at the open). Does nothing if nothing is due.
    function poke() external {
        if (!isBound) revert PoolNotBound();
        poolManager.unlock(abi.encode(Action.POKE, bytes("")));
    }

    /// @notice Collects the fees earned so far and pays the curator its performance fees.
    /// @dev Only the curator can call it: if anyone could, a curator contract that forwards what its own claim
    /// returns would see the tokens arrive unannounced.
    function claimCuratorFees() external returns (uint256 amount0, uint256 amount1) {
        if (msg.sender != curator) revert NotCurator();
        return _payCurator();
    }

    function _collectFees() internal override {
        if (_isDeployed()) poolManager.unlock(abi.encode(Action.COLLECT, bytes("")));
    }

    function _settleCuratorFees() internal override {
        if (curator != address(0)) _payCurator();
    }

    function _payCurator() internal returns (uint256 amount0, uint256 amount1) {
        _collectFees();
        (amount0, amount1) = (curatorFees0, curatorFees1);
        (curatorFees0, curatorFees1) = (0, 0);
        address to = curator;
        if (amount0 > 0) IERC20(Currency.unwrap(poolKey.currency0)).safeTransfer(to, amount0);
        if (amount1 > 0) IERC20(Currency.unwrap(poolKey.currency1)).safeTransfer(to, amount1);
        emit CuratorFeesClaimed(to, amount0, amount1);
    }

    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (Action action, bytes memory params) = abi.decode(data, (Action, bytes));
        PoolKey memory key = poolKey;

        if (action == Action.POKE) {
            Snapshot memory s = _observe();
            if (_needsRebalance(s)) _rebalance(key, s);
            return "";
        }
        if (action == Action.DEPOSIT) return _depositUnlocked(key, params);
        if (action == Action.WITHDRAW) return _withdrawUnlocked(key, params);

        // COLLECT: touching a position with zero liquidity change collects its fees (and takes the curator's cut).
        PoolId id = key.toId();
        if (_liquidityOf(id, baseRange, BASE_SALT) > 0) _modify(key, baseRange, 0, BASE_SALT);
        if (_liquidityOf(id, limitRange, LIMIT_SALT) > 0) _modify(key, limitRange, 0, LIMIT_SALT);
        _settleAll(key);
        return "";
    }

    function _depositUnlocked(PoolKey memory key, bytes memory params) internal returns (bytes memory) {
        (address payer, uint256 amount, uint256 max0, uint256 max1) =
            abi.decode(params, (address, uint256, uint256, uint256));

        Snapshot memory s = _observe();
        if (s.session == Session.HALTED) revert TradingHalted();
        _checkDeviation(key, s);

        (uint256 amount0, uint256 amount1) = _inKind(key, amount, shares.totalSupply(), true);
        if (amount0 > max0 || amount1 > max1) revert Slippage();

        IERC20(Currency.unwrap(key.currency0)).safeTransferFrom(payer, address(this), amount0);
        IERC20(Currency.unwrap(key.currency1)).safeTransferFrom(payer, address(this), amount1);
        _settleAll(key);
        return abi.encode(amount0, amount1);
    }

    function _withdrawUnlocked(PoolKey memory key, bytes memory params) internal returns (bytes memory) {
        (address owner, uint256 amount, uint256 min0, uint256 min1, address to) =
            abi.decode(params, (address, uint256, uint256, uint256, address));

        // Withdrawals read neither the oracle nor the session: LPs can always leave, even if the oracle is down or
        // broken. There is no price check either: a pro-rata in-kind exit at a pushed pool price does not pay the
        // pusher, so there is nothing to defend that would justify blocking exits.

        (uint256 out0, uint256 out1) = _inKind(key, amount, shares.totalSupply(), false);
        shares.burn(owner, amount);
        if (out0 < min0 || out1 < min1) revert Slippage();

        _settleAll(key);
        IERC20(Currency.unwrap(key.currency0)).safeTransfer(to, out0);
        IERC20(Currency.unwrap(key.currency1)).safeTransfer(to, out1);
        return abi.encode(out0, out1);
    }

    /// @dev The in-kind amounts for `shares` out of `supply`: the liquidity added or removed in each range, plus the
    /// same fraction of the idle tokens (fees just collected included). Deposits round up, withdrawals round down.
    function _inKind(PoolKey memory key, uint256 amount, uint256 supply, bool isDeposit)
        internal
        returns (uint256 amount0, uint256 amount1)
    {
        (uint256 idle0, uint256 idle1) = _balances(key);
        uint256 fees0;
        uint256 fees1;
        (amount0, amount1, fees0, fees1) = _scaleRanges(key, amount, supply, isDeposit);
        if (isDeposit) {
            amount0 += FullMath.mulDivRoundingUp(idle0 + fees0, amount, supply);
            amount1 += FullMath.mulDivRoundingUp(idle1 + fees1, amount, supply);
        } else {
            amount0 += FullMath.mulDiv(idle0 + fees0, amount, supply);
            amount1 += FullMath.mulDiv(idle1 + fees1, amount, supply);
        }
    }

    /// @dev Adds (deposit) or removes (withdraw) `shares / supply` of each range's liquidity. Touching a range also
    /// collects all its fees, which are returned separately so they can be shared out as idle tokens.
    /// Deposits round the liquidity up, withdrawals round it down: the vault never loses to rounding.
    function _scaleRanges(PoolKey memory key, uint256 amount, uint256 supply, bool isDeposit)
        internal
        returns (uint256 principal0, uint256 principal1, uint256 fees0, uint256 fees1)
    {
        (BalanceDelta principal, BalanceDelta fees) = _scaleRange(key, baseRange, BASE_SALT, amount, supply, isDeposit);
        (BalanceDelta principalLimit, BalanceDelta feesLimit) =
            _scaleRange(key, limitRange, LIMIT_SALT, amount, supply, isDeposit);
        principal = principal + principalLimit;
        fees = fees + feesLimit;

        // Deposits owe principal (negative delta), withdrawals receive it (positive delta).
        principal0 = _abs(principal.amount0());
        principal1 = _abs(principal.amount1());
        fees0 = uint128(fees.amount0());
        fees1 = uint128(fees.amount1());
    }

    function _scaleRange(
        PoolKey memory key,
        Range memory r,
        bytes32 salt,
        uint256 amount,
        uint256 supply,
        bool isDeposit
    ) internal returns (BalanceDelta, BalanceDelta) {
        uint128 liquidity = _liquidityOf(key.toId(), r, salt);
        if (liquidity == 0) return (BalanceDelta.wrap(0), BalanceDelta.wrap(0));

        uint256 delta = isDeposit
            ? FullMath.mulDivRoundingUp(liquidity, amount, supply)
            : FullMath.mulDiv(liquidity, amount, supply);
        return _modify(key, r, isDeposit ? int256(delta) : -int256(delta), salt);
    }

    function _abs(int128 x) internal pure returns (uint256) {
        return uint256(uint128(x < 0 ? -x : x));
    }

    // ---------------------------------------------------------------------
    // Market observation
    // ---------------------------------------------------------------------

    /// @dev Reads the oracle, applies the halt flag, detects reopenings, and returns the effective session.
    function _observe() internal returns (Snapshot memory s) {
        (Session market, uint256 price, IAfterbellOracle.MarketReport memory report) = _readMarket();

        uint64 until = reopenUntil;
        if (_startsReopen(market)) {
            until = uint64(block.timestamp) + reopenWindow;
            reopenUntil = until;
            emit ReopenStarted(until);
        }
        Session last = lastMarketSession;
        if (market != last) {
            lastMarketSession = market;
            emit SessionChanged(last, market);
        }
        lastObservedAt = uint64(block.timestamp);

        s = _snapshot(market, price, report, until);
    }

    /// @notice What the hook would see right now, without changing state.
    function currentSnapshot() public view returns (Snapshot memory) {
        (Session market, uint256 price, IAfterbellOracle.MarketReport memory report) = _readMarket();
        uint64 until = _startsReopen(market) ? uint64(block.timestamp) + reopenWindow : reopenUntil;
        return _snapshot(market, price, report, until);
    }

    /// @dev A reopen window starts when the market is open again and either:
    ///  - the last recorded market session was CLOSED or HALTED, or
    ///  - the hook has not observed the market for more than `reopenAfterSilence`.
    /// The second rule matters because a swap that reverts (halted, disabled session) cannot record anything: an
    /// oracle outage or a weekend with no keeper leaves no trace except the silence. Whatever happened during the
    /// silence, the hook did not see it, so it treats the first observation afterwards as a reopen.
    function _startsReopen(Session market) internal view returns (bool) {
        if (!SessionLib.isOpen(market)) return false;
        Session last = lastMarketSession;
        if (last == Session.CLOSED || last == Session.HALTED) return true;
        return lastObservedAt != 0 && block.timestamp > uint256(lastObservedAt) + reopenAfterSilence;
    }

    function _readMarket()
        internal
        view
        returns (Session market, uint256 price, IAfterbellOracle.MarketReport memory report)
    {
        report = oracle.latestReport();
        (market, price) = SessionLib.classify(report, block.timestamp, maxStaleness);
        if (halted) (market, price) = (Session.HALTED, 0);
    }

    function _snapshot(Session market, uint256 price, IAfterbellOracle.MarketReport memory report, uint64 until)
        internal
        view
        returns (Snapshot memory s)
    {
        s.market = market;
        s.until = until;
        s.session = (SessionLib.isOpen(market) && block.timestamp < until) ? Session.REOPEN : market;
        if (price != 0) {
            s.price = price;
            s.spreadBps = SessionLib.spreadBps(report, price);
            (s.sqrtPriceX96, s.tick) = math.oraclePrice(price, stockIsCurrency0, _decimals0, _decimals1);
        }
    }

    function _onHaltChange(bool isHalted) internal override {
        // Record the halt right away, so the first observation after `resume` starts a reopen window even if no
        // swap or poke happened during the halt.
        if (isHalted && lastMarketSession != Session.HALTED) {
            emit SessionChanged(lastMarketSession, Session.HALTED);
            lastMarketSession = Session.HALTED;
        }
    }

    /// @dev Which session's parameters apply. During REOPEN that is the REOPEN slot if the venue has configured it;
    /// otherwise the underlying market session, so an unconfigured REOPEN never means a one-tick range.
    function _paramSession(Snapshot memory s) internal view returns (Session) {
        if (s.session != Session.REOPEN) return s.session;
        return _bounds[uint8(Session.REOPEN)].allowed ? Session.REOPEN : s.market;
    }

    /// @dev During REOPEN the pool trades if the underlying market session is enabled.
    function _tradingEnabled(Snapshot memory s) internal view returns (bool) {
        if (s.session == Session.HALTED) return false;
        Session active = s.session == Session.REOPEN ? s.market : s.session;
        return effectiveParams(active).enabled;
    }

    // ---------------------------------------------------------------------
    // Fees
    // ---------------------------------------------------------------------

    /// @notice The LP fee a swap would pay right now.
    function currentFee() external view returns (uint24) {
        return _swapFee(currentSnapshot());
    }

    /// @dev fee = the session's fee
    ///          + during REOPEN, a surge that decays linearly to zero over the window
    ///      and never less than half the quoted bid/ask spread: the pool should not quote tighter than the market it
    ///      follows. The spread floor is capped by the venue's max fee for the session.
    function _swapFee(Snapshot memory s) internal view returns (uint24 fee) {
        Session base = s.session == Session.REOPEN ? s.market : s.session;
        fee = effectiveParams(base).fee;

        if (_paramSession(s) == Session.REOPEN) {
            uint24 surge = effectiveParams(Session.REOPEN).fee;
            if (surge > fee) {
                uint256 remaining = s.until - block.timestamp;
                if (remaining > reopenWindow) remaining = reopenWindow;
                fee += uint24(uint256(surge - fee) * remaining / reopenWindow);
            }
        }

        // The floor can only raise the fee, never lower it, and only up to the venue's cap for the session.
        uint256 spreadFloor = s.spreadBps * 50; // half the spread; 1 bp = 100 pips
        uint24 cap = _bounds[uint8(_paramSession(s))].maxFee;
        if (spreadFloor > cap) spreadFloor = cap;
        if (spreadFloor > fee) fee = uint24(spreadFloor);
    }

    // ---------------------------------------------------------------------
    // Rebalancing
    // ---------------------------------------------------------------------

    /// @dev Rebalance when: liquidity is deployed but should not be (halt, disabled session); liquidity should be
    /// deployed but is not; the session changed; or the oracle moved `driftTicks` away from the range centre.
    ///
    /// Only the oracle and the clock can trigger a rebalance; the pool price is deliberately not a trigger, so pushing
    /// it around cannot make the hook do anything. That is also why there is no once-per-block limit on these
    /// triggers: a limit would let someone spend the block's rebalance with `poke()` just before an oracle update
    /// and then trade against the stale range for the rest of the block. The one exception is re-deploying after
    /// a rebalance that placed nothing (dust balances), which is limited to once per block so it cannot loop.
    function _needsRebalance(Snapshot memory s) internal view returns (bool) {
        bool deployed = _isDeployed();
        bool active = _tradingEnabled(s) && shares.totalSupply() > 0;

        if (!active) return deployed;
        if (!deployed) return _lastRebalanceBlock != block.number;
        if (s.session != positionSession) return true;

        int24 drift = s.tick - anchorTick;
        if (drift < 0) drift = -drift;
        return drift >= effectiveParams(_paramSession(s)).driftTicks;
    }

    function _isDeployed() internal view returns (bool) {
        PoolId id = poolKey.toId();
        return _liquidityOf(id, baseRange, BASE_SALT) > 0 || _liquidityOf(id, limitRange, LIMIT_SALT) > 0;
    }

    /// @dev Must run while the PoolManager is unlocked (inside beforeSwap or unlockCallback).
    function _rebalance(PoolKey memory key, Snapshot memory s) internal {
        _lastRebalanceBlock = uint64(block.number);

        // 1. Pull everything. Fees come back with the principal and are reinvested below.
        _removeAll(key);
        delete baseRange;
        delete limitRange;
        positionSession = s.session;

        if (!_tradingEnabled(s)) {
            _settleAll(key);
            emit Rebalanced(s.session, s.tick, 0, 0, 0, 0);
            return;
        }

        // 2. Pool is empty: move its price to the oracle for free.
        _movePrice(key, s.sqrtPriceX96);

        // 3. Main range around the oracle price, as wide as the session asks for.
        int24 spacing = key.tickSpacing;
        int24 center = OraclePriceLib.floorTick(s.tick, spacing);
        int24 halfWidth = OraclePriceLib.ceilWidth(effectiveParams(_paramSession(s)).halfWidth, spacing);
        Range memory base;
        (base.lower, base.upper) = OraclePriceLib.clampRange(center - halfWidth, center + halfWidth, spacing);

        (uint256 avail0, uint256 avail1) = _available(key);
        // An empty range is only possible at the extreme ends of the tick space.
        if (base.lower >= base.upper) base.upper = base.lower + spacing;
        uint128 baseLiquidity =
            math.liquidityFor(s.sqrtPriceX96, base.lower, base.upper, _shave(avail0), _shave(avail1));
        if (baseLiquidity > 0) {
            _modify(key, base, int256(uint256(baseLiquidity)), BASE_SALT);
            baseRange = base;
        }

        // 4. Leftover goes into a one-sided range next to the price: surplus token0 is offered just above the price,
        // surplus token1 bids just below. Trades that fill it bring the vault back towards balance. Above the price
        // a range only takes token0, below it only token1, so `liquidityFor` uses just the surplus side.
        (avail0, avail1) = _available(key);
        Range memory limit;
        uint128 limitLiquidity;
        (limit.lower, limit.upper) = _valueIn1(avail0, s.sqrtPriceX96) > avail1
            ? OraclePriceLib.clampRange(center + spacing, center + spacing + halfWidth, spacing)
            : OraclePriceLib.clampRange(center - halfWidth, center, spacing);
        if (limit.lower < limit.upper) {
            limitLiquidity = math.liquidityFor(s.sqrtPriceX96, limit.lower, limit.upper, _shave(avail0), _shave(avail1));
        }
        if (limitLiquidity > 0) {
            _modify(key, limit, int256(uint256(limitLiquidity)), LIMIT_SALT);
            limitRange = limit;
        }

        _settleAll(key);
        anchorTick = s.tick;
        emit Rebalanced(s.session, s.tick, baseRange.lower, baseRange.upper, limitRange.lower, limitRange.upper);
    }

    /// @dev Moves the pool price with a 1-wei exact-input swap and a price limit equal to the target. With no
    /// liquidity in the way, the swap walks the price to the limit and nothing is exchanged. The hook's own swap
    /// does not trigger its beforeSwap (`noSelfCall`).
    function _movePrice(PoolKey memory key, uint160 target) internal {
        (uint160 current,,,) = poolManager.getSlot0(key.toId());
        if (current == target) return;
        poolManager.swap(
            key, SwapParams({zeroForOne: target < current, amountSpecified: -1, sqrtPriceLimitX96: target}), ""
        );
        emit PriceMoved(current, target);
    }

    function _removeAll(PoolKey memory key) internal {
        PoolId id = key.toId();
        uint128 liquidity = _liquidityOf(id, baseRange, BASE_SALT);
        if (liquidity > 0) _modify(key, baseRange, -int256(uint256(liquidity)), BASE_SALT);
        liquidity = _liquidityOf(id, limitRange, LIMIT_SALT);
        if (liquidity > 0) _modify(key, limitRange, -int256(uint256(liquidity)), LIMIT_SALT);
    }

    // ---------------------------------------------------------------------
    // PoolManager plumbing
    // ---------------------------------------------------------------------

    function _modify(PoolKey memory key, Range memory r, int256 liquidityDelta, bytes32 salt)
        internal
        returns (BalanceDelta principal, BalanceDelta fees)
    {
        (BalanceDelta callerDelta, BalanceDelta feesAccrued) = poolManager.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: r.lower, tickUpper: r.upper, liquidityDelta: liquidityDelta, salt: salt}),
            ""
        );
        principal = callerDelta - feesAccrued;

        // Touching a position collects all of its fees. The curator's cut is set aside here, the only place fees
        // enter the hook, and the rest is returned as the vault's.
        uint256 pf = effectivePerformanceFee();
        uint128 cut0 = uint128(uint256(uint128(feesAccrued.amount0())) * pf / 1e6);
        uint128 cut1 = uint128(uint256(uint128(feesAccrued.amount1())) * pf / 1e6);
        curatorFees0 += cut0;
        curatorFees1 += cut1;
        fees = feesAccrued - toBalanceDelta(int128(cut0), int128(cut1));
    }

    /// @dev Clears the hook's open balances with the PoolManager: pays what it owes, takes what it is owed.
    function _settleAll(PoolKey memory key) internal {
        _settle(key.currency0);
        _settle(key.currency1);
    }

    function _settle(Currency currency) internal {
        int256 delta = poolManager.currencyDelta(address(this), currency);
        if (delta < 0) currency.settle(poolManager, address(this), uint256(-delta), false);
        else if (delta > 0) currency.take(poolManager, address(this), uint256(delta), false);
    }

    /// @dev Vault tokens the hook can spend right now: its balance plus what the PoolManager owes it, minus the
    /// curator's fees. Signed arithmetic: fees just collected are owed by the PoolManager, not yet in the balance.
    function _available(PoolKey memory key) internal view returns (uint256 a0, uint256 a1) {
        a0 = uint256(
            int256(key.currency0.balanceOf(address(this))) + poolManager.currencyDelta(address(this), key.currency0)
                - int256(uint256(curatorFees0))
        );
        a1 = uint256(
            int256(key.currency1.balanceOf(address(this))) + poolManager.currencyDelta(address(this), key.currency1)
                - int256(uint256(curatorFees1))
        );
    }

    /// @dev Idle vault tokens: the hook's balance minus the curator's fees. Only called with all balances settled.
    function _balances(PoolKey memory key) internal view returns (uint256, uint256) {
        return
            (
                key.currency0.balanceOf(address(this)) - curatorFees0,
                key.currency1.balanceOf(address(this)) - curatorFees1
            );
    }

    function _liquidityOf(PoolId id, Range memory r, bytes32 salt) internal view returns (uint128 liquidity) {
        if (r.lower == r.upper) return 0;
        (liquidity,,) = poolManager.getPositionInfo(id, address(this), r.lower, r.upper, salt);
    }

    /// @dev Adding liquidity rounds the amounts up by a wei; keep a margin so the add never needs more than we have.
    function _shave(uint256 amount) internal pure returns (uint256) {
        return amount > 2 ? amount - 2 : 0;
    }

    function _valueIn1(uint256 amount0, uint160 sqrtPriceX96) internal pure returns (uint256) {
        return FullMath.mulDiv(FullMath.mulDiv(amount0, sqrtPriceX96, 1 << 96), sqrtPriceX96, 1 << 96);
    }

    /// @dev Deposits are priced in kind off the deployed ranges, so the check only matters while liquidity is deployed.
    /// The pool price may trail the oracle by up to the drift threshold before the hook re-centres, so that much is
    /// always tolerated on top of `maxDeviationTicks`.
    function _checkDeviation(PoolKey memory key, Snapshot memory s) internal view {
        if (!_isDeployed()) return;
        (, int24 poolTick,,) = poolManager.getSlot0(key.toId());
        int24 diff = poolTick - s.tick;
        if (diff < 0) diff = -diff;
        if (diff > maxDeviationTicks + effectiveParams(_paramSession(s)).driftTicks) {
            revert PriceDeviation(poolTick, s.tick);
        }
    }

    function _checkLP() internal view {
        if (!isAllowedLP[msg.sender]) revert NotAllowedLP(msg.sender);
    }
}
