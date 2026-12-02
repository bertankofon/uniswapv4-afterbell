// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

interface IAllowlist {
    function isAllowedLP(address account) external view returns (bool);
}

/// @title AfterbellShares
/// @notice The vault's share token (ABLP). Deployed by the hook in its constructor; only the hook mints and burns.
/// @dev A separate contract so the hook stays under the 24 KB code size limit. Shares may only be held by LPs on the
/// venue's allowlist: minting and transfers to anyone else revert. Burning is always allowed, so an LP the venue
/// removes from the allowlist can still withdraw.
contract AfterbellShares is ERC20 {
    error NotHook();
    error NotAllowedLP(address account);

    /// @dev Burned on the first deposit, so it is exempt from the allowlist.
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    /// @notice The hook (and vault) these shares belong to.
    address public immutable hook;

    constructor() ERC20("Afterbell LP", "ABLP") {
        hook = msg.sender;
    }

    function mint(address to, uint256 amount) external {
        if (msg.sender != hook) revert NotHook();
        _mint(to, amount);
    }

    /// @dev The hook only ever burns the shares of the account that is withdrawing.
    function burn(address from, uint256 amount) external {
        if (msg.sender != hook) revert NotHook();
        _burn(from, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (to != address(0) && to != DEAD && !IAllowlist(hook).isAllowedLP(to)) revert NotAllowedLP(to);
        super._update(from, to, value);
    }
}
