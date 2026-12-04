// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IERC20Mintable } from "../utils/IERC20Mintable.sol";
import { EIP3009Upgradeable } from "./EIP3009Upgradeable.sol";
import { StablecoinTemplateV3Base } from "./StablecoinTemplateV3Base.sol";
import {
    StablecoinTemplateV3Storage,
    StablecoinTemplateV3StorageLib
} from "./StablecoinTemplateV3Storage.sol";
import {
    ERC20Upgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title StablecoinTemplateV3
/// @author Bridge
/// @notice Wrapped stablecoin backed by reserve ledger tokens held in the contract
/// @dev Supports wrap/unwrap operations and migration from direct mint/burn to wrapped mode
contract StablecoinTemplateV3 is StablecoinTemplateV3Base, EIP3009Upgradeable {

    using SafeERC20 for IERC20Mintable;

    /// @notice Role that may move coins out of a blocked address. Granted by the admin only to the
    /// TokenAuthority's force-transfer seize handler, which only the TokenAuthority can call after
    /// it has checked the Seizure Wallet list.
    bytes32 public constant FORCE_TRANSFER_ROLE = keccak256("FORCE_TRANSFER_ROLE");

    IERC20Mintable public immutable RESERVE_LEDGER_ADDRESS;

    constructor(address _reserveLedgerAddress, address _authRegistry)
        StablecoinTemplateV3Base(_authRegistry)
    {
        _disableInitializers();
        RESERVE_LEDGER_ADDRESS = IERC20Mintable(_reserveLedgerAddress);
    }

    /**
     * @dev Creates `amount` tokens and assigns them to `to`, increasing
     * the total supply.
     *
     * Emits a {Transfer} event with `from` set to the zero address.
     * Emits a {Minted} event with `to` set to to, `amount` set to the amount, and `sender` set to
     * the sender.
     *
     * Requirements:
     *
     * - `to` cannot be the zero address.
     * - `to` must be on the list of addresses that can accept a minted tokens
     * - This function requires that the caller has approved at least `amount` of the reserve ledger
     * token to the contract.
     */
    function wrap(address to, uint256 amount) public {
        require(amount > 0, AmountCannotBeZero());
        require(isMintRecipient(to), AccountNotValidRecipient());
        require(totalSupply() + amount <= getMaxSupply(), MaxSupplyExceeded());

        RESERVE_LEDGER_ADDRESS.safeTransferFrom(msg.sender, address(this), amount);

        _mint(to, amount);

        emit Minted(amount, to, msg.sender);
    }

    /**
     * @dev Destroys `amount` tokens from `sender`, reducing the
     * total supply.
     *
     * Emits a {Transfer} event with `to` set to the zero address.
     * Emits a {Burned} event with `amount` set to the amount, and `sender` set to the sender.
     *
     * Requirements:
     *
     * - `sender` must have at least `amount` tokens.
     * - This function requires that the caller has the MINTER_ROLE.
     */
    function unwrap(uint256 amount) public onlyRole(MINTER_ROLE) {
        _burn(msg.sender, amount);
        RESERVE_LEDGER_ADDRESS.safeTransfer(msg.sender, amount);

        emit Burned(amount, msg.sender);
    }

    /**
     * @dev Creates `amount` tokens and assigns them to `to`, increasing
     * the total supply.
     *
     * Emits a {Transfer} event with `from` set to the zero address.
     * Emits a {Minted} event with `to` set to to, `amount` set to the amount, and `sender` set to
     * the sender.
     *
     * Requirements:
     *
     * - `to` cannot be the zero address.
     * - The sum of `amount` and totalSupply cannot go over the maxSupply.
     * - `to` must be on the list of addresses that can accept a minted tokens
     */
    function mint(address to, uint256 amount) public virtual onlyRole(MINTER_ROLE) {
        require(
            !StablecoinTemplateV3StorageLib.getStorage()._migrationToWrappedCompleted,
            MigrationToWrappedCompleted()
        );
        StablecoinTemplateV3Storage storage $ = StablecoinTemplateV3StorageLib.getStorage();
        require(totalSupply() + amount <= $._maxSupply, MaxSupplyExceeded());
        require(isMintRecipient(to), AccountNotValidRecipient());

        _mint(to, amount);

        emit Minted(amount, to, msg.sender);
    }

    /**
     * @dev Destroys `amount` tokens from `sender`, reducing the
     * total supply.
     *
     * Emits a {Transfer} event with `to` set to the zero address.
     * Emits a {Burned} event with `amount` set to the amount, and `sender` set to the sender.
     *
     * Requirements:
     *
     * - `sender` must have at least `amount` tokens.
     */
    function burn(uint256 amount) public virtual onlyRole(MINTER_ROLE) {
        require(
            !StablecoinTemplateV3StorageLib.getStorage()._migrationToWrappedCompleted,
            MigrationToWrappedCompleted()
        );
        _burn(msg.sender, amount);

        emit Burned(amount, msg.sender);
    }

    /**
     * @notice Permanently locks direct mint/burn. Wrap, unwrap, and blocked-address burns remain
     * available.
     * @dev One-way and irreversible. Requires this contract to already hold reserve ledger tokens
     * equal to total supply, i.e. the stablecoin is fully collateralized at the moment of
     * migration; reverts with {ReserveLedgerBalanceMismatch} otherwise.
     *
     * Emits a {MigrationHasCompleted} event.
     */
    function completeMigrationToWrapped() public onlyRole(DEFAULT_ADMIN_ROLE) {
        StablecoinTemplateV3StorageLib.getStorage()._migrationToWrappedCompleted = true;
        require(
            RESERVE_LEDGER_ADDRESS.balanceOf(address(this)) == totalSupply(),
            ReserveLedgerBalanceMismatch()
        );
        emit MigrationHasCompleted(msg.sender);
    }

    /**
     * @dev Burns the entire balance of a blocked address.
     *
     * Temporarily bypasses this token's transfer-policy checks for all addresses during the
     * burn and reserve-token transfer, then clears the bypass. Registry authorization is unchanged.
     * Transfers matching reserve ledger tokens to the caller without burning those reserves.
     *
     * Requirements:
     * - `account` must be blocked
     * - `account` must have a balance greater than 0
     * - This function requires that the caller has the BLOCKED_ADDRESS_BURNER_ROLE.
     */
    function burnFromBlockedAddress(address account) public onlyRole(BLOCKED_ADDRESS_BURNER_ROLE) {
        require(isBlocked(account), AddressIsNotBlocked());

        uint256 accountBalance = balanceOf(account);
        require(accountBalance > 0, NoBalanceToBurn());

        // Temporarily bypass this token's transfer-policy checks so _burn can destroy the blocked
        // account's balance. _burn treats the operation as a transfer to the zero address.
        StablecoinTemplateV3StorageLib.setTemporaryUnblockStatus(true);
        _burn(account, accountBalance);
        RESERVE_LEDGER_ADDRESS.safeTransfer(msg.sender, accountBalance);
        StablecoinTemplateV3StorageLib.setTemporaryUnblockStatus(false);

        emit BurnedFromBlockedAddress(accountBalance, account, msg.sender);
    }

    /**
     * @dev Moves `amount` from the blocked address `from` to `to`, past the freeze and pause
     * checks that stop every other transfer.
     *
     * Used to seize a frozen holder's coins. The reserve ledger tokens backing them stay in this
     * contract, so supply and backing are unchanged; a burn and re-mint would strand that backing
     * instead. The destination list is checked by the caller, not here.
     *
     * Only the holder's freeze is bypassed: the temporary unblock flag would also let a blocked
     * `to` receive, so `to` is checked explicitly first.
     *
     * Emits a {ForceTransferred} event.
     *
     * Requirements:
     * - `from` must be blocked
     * - `to` must not be blocked
     * - `amount` must be greater than 0 and at most `from`'s balance
     * - This function requires that the caller has the FORCE_TRANSFER_ROLE.
     */
    function forceTransfer(address from, address to, uint256 amount)
        public
        onlyRole(FORCE_TRANSFER_ROLE)
    {
        require(isBlocked(from), AddressIsNotBlocked());
        require(!isBlocked(to), AddressBlocked());
        require(amount > 0, AmountCannotBeZero());

        // Both flags are transient and cleared straight after the move, so no other transfer in
        // the same transaction can pass the freeze or pause checks.
        StablecoinTemplateV3StorageLib.setTemporaryUnblockStatus(true);
        StablecoinTemplateV3StorageLib.setTemporaryPauseBypassStatus(true);
        _transfer(from, to, amount);
        StablecoinTemplateV3StorageLib.setTemporaryPauseBypassStatus(false);
        StablecoinTemplateV3StorageLib.setTemporaryUnblockStatus(false);

        emit ForceTransferred(amount, from, to, msg.sender);
    }

    /**
     * @dev Retrieves `decimals`. Override required because both StablecoinTemplateV3Base and
     * EIP3009Upgradeable inherit ERC20Upgradeable.
     */
    function decimals()
        public
        view
        virtual
        override(ERC20Upgradeable, StablecoinTemplateV3Base)
        returns (uint8)
    {
        return super.decimals();
    }

    /**
     * @dev See {StablecoinTemplateV3Base-_update}. Override required because both
     * StablecoinTemplateV3Base and EIP3009Upgradeable inherit ERC20Upgradeable.
     */
    function _update(address from, address to, uint256 amount)
        internal
        override(ERC20Upgradeable, StablecoinTemplateV3Base)
    {
        super._update(from, to, amount);
    }

    /**
     * @dev See {StablecoinTemplateV3Base-_spendAllowance}. Override required because both
     * StablecoinTemplateV3Base and EIP3009Upgradeable inherit ERC20Upgradeable.
     */
    function _spendAllowance(address _owner, address _spender, uint256 _amount)
        internal
        override(ERC20Upgradeable, StablecoinTemplateV3Base)
    {
        super._spendAllowance(_owner, _spender, _amount);
    }

}
