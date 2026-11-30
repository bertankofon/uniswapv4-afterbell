// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IAfterbellOracle, MarketStatus} from "../interfaces/IAfterbellOracle.sol";

/// @notice Market phases Afterbell manages liquidity for.
/// @dev REGULAR..CLOSED come from the oracle's `marketStatus`. HALTED comes from the halt relay or from an oracle
/// report that cannot be trusted. REOPEN is an overlay: a fixed window after the market comes back from CLOSED or
/// HALTED, during which ranges are wider and a decaying surge fee applies.
enum Session {
    REGULAR,
    EXTENDED,
    OVERNIGHT,
    CLOSED,
    HALTED,
    REOPEN
}

uint256 constant SESSION_COUNT = 6;

/// @title SessionLib
/// @notice Turns a Chainlink Data Streams v11-style report into a session and a usable price.
/// @dev Fail-safe by design: anything we cannot trust maps to HALTED, and HALTED means no trading.
library SessionLib {
    /// @notice Classifies a report.
    /// @param r The latest report.
    /// @param nowTs Current block timestamp.
    /// @param maxStaleness Max age (seconds) of `observationsTimestamp` before the report is considered stale.
    /// @return session The market session (never REOPEN; the hook adds that overlay).
    /// @return price Usable 18-decimal price (quote per stock), 0 when session is HALTED.
    function classify(IAfterbellOracle.MarketReport memory r, uint256 nowTs, uint256 maxStaleness)
        internal
        pure
        returns (Session session, uint256 price)
    {
        // Expired or stale reports: the provider has stopped speaking, so we stop quoting.
        if (nowTs > r.expiresAt) return (Session.HALTED, 0);
        if (r.observationsTimestamp + maxStaleness < nowTs) return (Session.HALTED, 0);

        price = usablePrice(r);
        if (price == 0) return (Session.HALTED, 0);

        uint32 s = r.marketStatus;
        if (s == MarketStatus.REGULAR) return (Session.REGULAR, price);
        if (s == MarketStatus.PRE_MARKET || s == MarketStatus.POST_MARKET) return (Session.EXTENDED, price);
        if (s == MarketStatus.OVERNIGHT) return (Session.OVERNIGHT, price);
        if (s == MarketStatus.CLOSED) return (Session.CLOSED, price);
        // UNKNOWN (0) or any value the schema may add later.
        return (Session.HALTED, 0);
    }

    /// @notice `mid` if it is positive; otherwise the bid/ask midpoint if the book is sane; otherwise 0.
    /// @dev Chainlink documents that `mid` can be 0 in thin overnight sessions while bid/ask are still published.
    function usablePrice(IAfterbellOracle.MarketReport memory r) internal pure returns (uint256) {
        if (r.mid > 0) return uint256(uint192(r.mid));
        if (r.bid > 0 && r.ask >= r.bid) return (uint256(uint192(r.bid)) + uint256(uint192(r.ask))) / 2;
        return 0;
    }

    /// @notice Quoted bid/ask spread in basis points of `price`, or 0 when the book is missing or crossed.
    function spreadBps(IAfterbellOracle.MarketReport memory r, uint256 price) internal pure returns (uint256) {
        if (price == 0 || r.bid <= 0 || r.ask <= r.bid) return 0;
        return (uint256(uint192(r.ask)) - uint256(uint192(r.bid))) * 10_000 / price;
    }

    /// @notice True for sessions where the underlying market is producing prices and the pool may trade.
    function isOpen(Session s) internal pure returns (bool) {
        return s == Session.REGULAR || s == Session.EXTENDED || s == Session.OVERNIGHT;
    }
}
