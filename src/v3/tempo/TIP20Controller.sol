// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Version } from "../../Version.sol";
import { IdempotencyKeys } from "../../idempotency/IdempotencyKeys.sol";
import { IIdempotencyKeyRegistry } from "../../idempotency/interfaces/IIdempotencyKeyRegistry.sol";
import { ISeize } from "../../seize/interfaces/ISeize.sol";
import { ReserveStore } from "./ReserveStore.sol";
import { ITIP20Controller } from "./interfaces/ITIP20Controller.sol";
import {
    AccessControlEnumerableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlEnumerableUpgradeable.sol";
import {
    UUPSUpgradeable
} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";

/// @title TIP20Controller
/// @notice A singleton controller contract that manages minting rate limits and allowances for
/// multiple stablecoins backed by a single reserve ledger token
/// @dev Uses ReserveStore contracts to hold reserve ledger tokens for each stablecoin.
///      Each stablecoin has its own ReserveStore to keep ledger tokens separate for reconciliation.
contract TIP20Controller is
    AccessControlEnumerableUpgradeable,
    UUPSUpgradeable,
    IdempotencyKeys,
    ITIP20Controller,
    Version
{

    using SafeERC20 for IERC20;
    using SafeERC20 for ITIP20;

    /*//////////////////////////////////////////////////////////////////////////
                                Immutable Variables
    //////////////////////////////////////////////////////////////////////////*/

    address public immutable RESERVE_LEDGER_TOKEN;

    uint256 public immutable ABSOLUTE_MAX = 1_000_000_000 * 1e6;

    /*//////////////////////////////////////////////////////////////////////////
                                Role Constants
    //////////////////////////////////////////////////////////////////////////*/

    bytes32 public constant MINT_RATE_LIMIT_SETTER_ROLE = keccak256("MINT_RATE_LIMIT_SETTER_ROLE");
    bytes32 public constant BURNER_ROLE = keccak256("BURNER_ROLE");
    bytes32 public constant UNWRAPPER_ROLE = keccak256("UNWRAPPER_ROLE");
    bytes32 public constant BRIDGE_ECOSYSTEM_CONTRACT_ROLE =
        keccak256("BRIDGE_ECOSYSTEM_CONTRACT_ROLE");
    bytes32 public constant STABLECOIN_PAUSER_ROLE = keccak256("STABLECOIN_PAUSER_ROLE");
    bytes32 public constant SEIZER_ROLE = keccak256("SEIZER_ROLE");

    /*//////////////////////////////////////////////////////////////////////////
                                State Variables
    //////////////////////////////////////////////////////////////////////////*/

    /// @notice Maps each stablecoin contract address and user address to the minter allowance for
    /// that user on the stablecoin.
    /// @dev minterAllowances[stablecoinContract][user] = minterAllowance (remaining tokens that can
    /// be minted by the user)
    mapping(address stablecoinContract => mapping(address user => uint256 minterAllowance)) public
        minterAllowances;

    /// @notice Maps each stablecoin contract address to its per-transaction mint limit.
    mapping(address stablecoinContract => uint256 mintTxnLimit) public mintTxnLimits;

    /// @notice Maps stablecoin contract address to its ReserveStore address
    mapping(address stablecoinContract => address reserveStore) public reserveStores;

    /// @notice Whether `mint` may omit idempotency keys (`Optional`) or requires them (`Required`)
    MintIntentVersion public mintIntentVersion;

    /// @notice Maps a stablecoin to whether or not minting/burning/wrapping/unwrapping is paused
    mapping(address stablecoinContract => bool isPaused) public stablecoinIsPaused;

    /// @notice The shared registry that owns all idempotency-key state
    /// @dev Shared with every other controller deployment so that keys are single-use across all
    /// of them. Declared here rather than in {IdempotencyKeys} so the slot is appended after this
    /// contract's existing variables instead of shifting them.
    IIdempotencyKeyRegistry public idempotencyKeyRegistry;

    /// @notice The TIP-403 policy listing the approved Seizure Wallets; 0 when seize is disabled
    /// @dev One list serves every stablecoin on this controller. A `uint64`, the TIP-403 ID type,
    /// so it packs into slot 5 beside {idempotencyKeyRegistry} (bytes 20 to 27). Those bytes were
    /// never written by any earlier version: v3.2.0 declared nothing past slot 2, and v3.3.0 kept
    /// only an address (`mintIntentRegistry`) in slot 5. So it reads 0, seize disabled, on every
    /// upgraded proxy.
    uint64 public seizureWalletPolicyId;

    /*//////////////////////////////////////////////////////////////////////////
                                    Constructor
    //////////////////////////////////////////////////////////////////////////*/

    /**
     * @notice Constructs the TIP20Controller contract
     * @param _reserveLedgerToken The address of the reserve ledger token
     * @param _disableInitializer Whether to disable the initializer (for proxy pattern)
     */
    constructor(address _reserveLedgerToken, bool _disableInitializer) {
        RESERVE_LEDGER_TOKEN = _reserveLedgerToken;

        if (_disableInitializer) {
            _disableInitializers();
        }
    }

    /*//////////////////////////////////////////////////////////////////////////
                                    Initializer
    //////////////////////////////////////////////////////////////////////////*/

    /**
     * @notice Initializes the TIP20Controller contract
     * @param _admin The address to be granted the admin role
     * @param _registry The shared idempotency-key registry. This TIP20Controller must be granted
     * CONTROLLER_ROLE on the registry before keys can be used.
     */
    function initialize(address _admin, address _registry) public initializer {
        __AccessControl_init();
        __UUPSUpgradeable_init();
        __IdempotencyKeys_init(_registry);

        _grantRole(DEFAULT_ADMIN_ROLE, _admin);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                        Mint
    //////////////////////////////////////////////////////////////////////////*/

    /**
     * @notice Mints stablecoins to a recipient address
     * @param stablecoinContract The address of the stablecoin contract to mint from
     * @param to The address to receive the minted tokens
     * @param amount The amount of tokens to mint
     * @dev Checks transaction limit and decrements minter allowance before minting.
     *      Only allowed when {mintIntentVersion} is {MintIntentVersion-Optional}.
     */
    function mint(address stablecoinContract, address to, uint256 amount) public {
        require(mintIntentVersion == MintIntentVersion.Optional, IdempotencyKeysRequired());
        _mintWithLimits(stablecoinContract, to, amount);
    }

    /**
     * @notice Mints stablecoins to a recipient address
     * @param stablecoinContract The address of the stablecoin contract to mint from
     * @param to The address to receive the minted tokens
     * @param amount The amount of tokens to mint
     * @param keys Idempotency keys to mark used. Empty skips the registry when Optional.
     * @dev Checks transaction limit and decrements minter allowance before minting.
     *      Non-empty `keys` are marked used in the shared registry before those checks; a later
     *      revert rolls the key state back. Empty `keys` is allowed only when
     *      {mintIntentVersion} is {MintIntentVersion-Optional}.
     */
    function mint(address stablecoinContract, address to, uint256 amount, bytes32[] calldata keys)
        public
    {
        if (keys.length == 0) {
            mint(stablecoinContract, to, amount);
            return;
        }

        _useKeys(false, keys);
        _mintWithLimits(stablecoinContract, to, amount);
    }

    /**
     * @notice Mints stablecoins to a specified address for bridge ecosystem contracts.
     * @dev Callable only by contracts with the BRIDGE_ECOSYSTEM_CONTRACT_ROLE.
     *      Does not enforce minter allowance or per-transaction mint limits.
     * @param stablecoinContract The address of the stablecoin contract to mint from.
     * @param to The recipient address that will receive the minted tokens.
     * @param amount The amount of tokens to mint.
     */
    function mintBridgeEcosystem(address stablecoinContract, address to, uint256 amount)
        public
        onlyRole(BRIDGE_ECOSYSTEM_CONTRACT_ROLE)
    {
        _mint(stablecoinContract, to, amount);
    }

    /**
     * @notice Burns tokens from the sender's balance for a given stablecoin contract
     * @dev Burns the stablecoin and also burns the underlying reserve ledger tokens.
     * @param stablecoinContract The address of the stablecoin contract
     * @param amount The amount of tokens to burn
     */
    function burn(address stablecoinContract, uint256 amount) public onlyRole(BURNER_ROLE) {
        _burn(stablecoinContract, amount);
    }

    /**
     * @notice Burns tokens, marking the given idempotency keys used.
     * @dev Keys can only be consumed once across mint and burn operations, registry-wide.
     * @param stablecoinContract The address of the stablecoin contract
     * @param amount The amount of tokens to burn
     * @param keys The idempotency keys to mark used
     */
    function burn(address stablecoinContract, uint256 amount, bytes32[] calldata keys)
        public
        onlyRole(BURNER_ROLE)
    {
        _useKeys(mintIntentVersion == MintIntentVersion.Optional, keys);
        _burn(stablecoinContract, amount);
    }

    /**
     * @notice Unwraps a given amount of a stablecoin for the caller
     * @dev Burns the stablecoin and transfers the underlying reserve tokens from
     *      the ReserveStore to the caller.
     * @param stablecoinContract The address of the stablecoin contract
     * @param amount The amount of tokens to unwrap
     */
    function unwrap(address stablecoinContract, uint256 amount) public onlyRole(UNWRAPPER_ROLE) {
        _checkPrecision(stablecoinContract);
        _requireStablecoinNotPaused(stablecoinContract);
        require(stablecoinContract != RESERVE_LEDGER_TOKEN, InvalidStablecoinContract());
        address reserveStore = _getOrCreateReserveStore(stablecoinContract);

        // Transfer stablecoin from sender to this contract and burn it
        IERC20(stablecoinContract).safeTransferFrom(msg.sender, address(this), amount);
        ITIP20(stablecoinContract).burn(amount);

        // Transfer reserve tokens from ReserveStore to the sender
        IERC20(RESERVE_LEDGER_TOKEN).safeTransferFrom(reserveStore, msg.sender, amount);

        emit Unwrap(msg.sender, stablecoinContract, amount);
    }

    /**
     * @notice Wraps reserve ledger tokens into the specified stablecoin and sends them to a
     * recipient.
     * @dev Transfers reserve tokens from caller to ReserveStore, then mints stablecoins to
     * recipient.
     * @param stablecoinContract The address of the target stablecoin contract.
     * @param to The address to receive the wrapped tokens.
     * @param amount The amount of reserve tokens to wrap.
     */
    function wrap(address stablecoinContract, address to, uint256 amount) public {
        _checkPrecision(stablecoinContract);
        _requireStablecoinNotPaused(stablecoinContract);
        require(stablecoinContract != RESERVE_LEDGER_TOKEN, InvalidStablecoinContract());
        require(amount > 0, AmountCannotBeZero());

        address reserveStore = _getOrCreateReserveStore(stablecoinContract);

        // Transfer reserve tokens from caller to ReserveStore
        IERC20(RESERVE_LEDGER_TOKEN).safeTransferFrom(msg.sender, reserveStore, amount);

        // Mint stablecoins to recipient
        ITIP20(stablecoinContract).mint(to, amount);

        emit Wrap(msg.sender, stablecoinContract, to, amount);
    }

    /**
     * @inheritdoc ISeize
     * @dev This controller has no seize handlers, so it checks the seize rules itself. They match
     * the TokenAuthority's seize handlers ({SeizeHandler-seize}) and raise the same {ISeize}
     * errors. Not gated by {setStablecoinPaused}, which halts issuance, not compliance actions.
     * @dev No reentrancy guard: it calls only the admin-configured stablecoin and the TIP-403
     * precompile, and TIP-20 coins do not call out during mint, burn, or transfer.
     */
    function seize(address stablecoinContract, address from, address to, uint256 amount)
        external
        onlyRole(SEIZER_ROLE)
    {
        require(seizureWalletPolicyId != 0, SeizeNotConfigured(stablecoinContract));

        // Seizing to the holder would be a no-op, and seizing to this controller would leave coins
        // only a seize could move again.
        require(to != from && to != address(this), InvalidSeizeDestination(to));
        require(_isSeizureWallet(to), DestinationNotSeizureWallet(to));
        require(_isHolderBlocked(stablecoinContract, from), HolderNotBlocked(from));

        IERC20 stablecoin = IERC20(stablecoinContract);
        uint256 holderBalance = stablecoin.balanceOf(from);
        require(amount > 0 && amount <= holderBalance, InvalidSeizeAmount(amount, holderBalance));
        uint256 destinationBalanceBefore = stablecoin.balanceOf(to);

        _executeSeize(stablecoinContract, from, to, amount);

        // The one outcome the move must produce.
        uint256 destinationBalanceAfter = stablecoin.balanceOf(to);
        require(
            destinationBalanceAfter == destinationBalanceBefore + amount,
            SeizeBalanceMismatch(to, destinationBalanceBefore + amount, destinationBalanceAfter)
        );

        emit Seized(stablecoinContract, from, to, amount, msg.sender);
    }

    /*//////////////////////////////////////////////////////////////////////////
                            Permissioned Setters
    //////////////////////////////////////////////////////////////////////////*/

    /**
     * @notice Sets the per-transaction mint limit for a stablecoin contract
     * @param stablecoinContract The address of the stablecoin contract
     * @param mintTxnLimit The per-transaction mint limit to set
     */
    function setTxnMintLimit(address stablecoinContract, uint256 mintTxnLimit)
        public
        onlyRole(MINT_RATE_LIMIT_SETTER_ROLE)
    {
        require(mintTxnLimit <= ABSOLUTE_MAX, AmountExceedsAbsoluteMax());
        mintTxnLimits[stablecoinContract] = mintTxnLimit;

        emit TxnMintLimitSet(msg.sender, stablecoinContract, mintTxnLimit);
    }

    /**
     * @notice Sets the mint allowance for a specific minter on a stablecoin contract
     * @param stablecoinContract The address of the stablecoin contract
     * @param minter The address of the minter
     * @param minterAllowance The allowance amount to set for the minter
     */
    function setMinterAllowance(address stablecoinContract, address minter, uint256 minterAllowance)
        public
        onlyRole(MINT_RATE_LIMIT_SETTER_ROLE)
    {
        require(minterAllowance <= ABSOLUTE_MAX, AmountExceedsAbsoluteMax());
        minterAllowances[stablecoinContract][minter] = minterAllowance;

        emit MinterAllowanceSet(msg.sender, stablecoinContract, minter, minterAllowance);
    }

    /**
     * @notice Sets the paused state for a stablecoin contract
     * @dev When paused, minting/burning/wrapping/unwrapping is disabled for the stablecoin.
     *      No-ops if the stablecoin is already in the requested state.
     * @param stablecoinContract The address of the stablecoin contract
     * @param pause True to pause the stablecoin, false to unpause
     */
    function setStablecoinPaused(address stablecoinContract, bool pause)
        external
        onlyRole(STABLECOIN_PAUSER_ROLE)
    {
        bool isStablecoinPaused = stablecoinIsPaused[stablecoinContract];

        if (isStablecoinPaused == pause) {
            return;
        }

        stablecoinIsPaused[stablecoinContract] = pause;

        emit StablecoinPauseSet(msg.sender, stablecoinContract, pause);
    }

    /**
     * @notice Sets or overrides the reserve store for a stablecoin contract
     * @dev Reserve stores are auto-deployed lazily if not set. This function allows
     *      pre-configuration or migration to a different reserve store.
     * @param stablecoinContract The address of the stablecoin contract
     * @param reserveStore The address of the reserve store
     */
    function setReserveStore(address stablecoinContract, address reserveStore)
        public
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        _requireStablecoinPaused(stablecoinContract);
        address oldReserveStore = reserveStores[stablecoinContract];

        if (oldReserveStore != address(0)) {
            IERC20(RESERVE_LEDGER_TOKEN)
                .safeTransferFrom(
                    oldReserveStore,
                    reserveStore,
                    IERC20(RESERVE_LEDGER_TOKEN).balanceOf(oldReserveStore)
                );
        }

        reserveStores[stablecoinContract] = reserveStore;

        emit ReserveStoreSet(msg.sender, stablecoinContract, reserveStore);
    }

    /**
     * @notice Sets whether `mint` requires idempotency keys
     * @dev When `Required`, three-argument `mint` and `mint` with empty `keys` revert with
     *      {IdempotencyKeysRequired}. `mintBridgeEcosystem` is unaffected.
     * @param _mintIntentVersion The new mint intent version
     */
    function setMintIntentVersion(MintIntentVersion _mintIntentVersion)
        public
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        mintIntentVersion = _mintIntentVersion;

        emit MintIntentVersionSet(msg.sender, mintIntentVersion);
    }

    /**
     * @notice Sets or clears the TIP-403 policy listing the approved Seizure Wallets
     * @dev 0 disables seize. The list is validated on every seize ({seize}), the same way the
     * TokenAuthority's seize handlers validate theirs.
     * @param policyId The Seizure Wallet policy ID
     */
    function setSeizureWalletPolicyId(uint64 policyId) external onlyRole(DEFAULT_ADMIN_ROLE) {
        seizureWalletPolicyId = policyId;

        emit SeizureWalletPolicyIdSet(msg.sender, policyId);
    }

    /*//////////////////////////////////////////////////////////////////////////
                                Getters
    //////////////////////////////////////////////////////////////////////////*/

    /**
     * @notice Gets the mint allowance for a specific minter on a stablecoin contract
     * @param stablecoinContract The address of the stablecoin contract
     * @param minter The address of the minter
     * @return minterAllowance The remaining allowance for the minter
     */
    function getMinterAllowance(address stablecoinContract, address minter)
        public
        view
        returns (uint256 minterAllowance)
    {
        return minterAllowances[stablecoinContract][minter];
    }

    /**
     * @notice Gets the per-transaction mint limit for a specific stablecoin contract
     * @param stablecoinContract The address of the stablecoin contract
     * @return mintTxnLimit The per-transaction mint limit
     */
    function getStablecoinTxnMintLimit(address stablecoinContract)
        public
        view
        returns (uint256 mintTxnLimit)
    {
        return mintTxnLimits[stablecoinContract];
    }

    /**
     * @notice Gets the reserve store for a specific stablecoin contract
     * @param stablecoinContract The address of the stablecoin contract
     * @return reserveStore The address of the reserve store
     */
    function getReserveStore(address stablecoinContract)
        public
        view
        returns (address reserveStore)
    {
        return reserveStores[stablecoinContract];
    }

    /*//////////////////////////////////////////////////////////////////////////
                                Upgrade Logic
    //////////////////////////////////////////////////////////////////////////*/

    /**
     * @notice Authorizes an upgrade to a new implementation
     * @dev Only callable by admin role, required by UUPS pattern
     * @param newImplementation The address of the new implementation contract
     */
    function _authorizeUpgrade(address newImplementation)
        internal
        override
        onlyRole(DEFAULT_ADMIN_ROLE)
    { }

    /*//////////////////////////////////////////////////////////////////////////
                                Internal Functions
    //////////////////////////////////////////////////////////////////////////*/

    /**
     * @notice Gets the reserve store for a stablecoin, deploying one if it doesn't exist
     * @dev Uses CREATE2 with salt derived from constructor args for deterministic addresses
     * @param stablecoinContract The address of the stablecoin contract
     * @return reserveStore The address of the reserve store
     */
    function _getOrCreateReserveStore(address stablecoinContract) internal returns (address) {
        address reserveStore = reserveStores[stablecoinContract];
        if (reserveStore == address(0)) {
            bytes32 salt = keccak256(
                abi.encodePacked(RESERVE_LEDGER_TOKEN, address(this), stablecoinContract)
            );
            reserveStore = address(
                new ReserveStore{ salt: salt }(
                    RESERVE_LEDGER_TOKEN, address(this), stablecoinContract
                )
            );
            reserveStores[stablecoinContract] = reserveStore;
            emit ReserveStoreSet(address(this), stablecoinContract, reserveStore);
        }
        return reserveStore;
    }

    function _mintWithLimits(address stablecoinContract, address to, uint256 amount) internal {
        require(amount > 0, AmountCannotBeZero());

        uint256 mintTxnLimit = mintTxnLimits[stablecoinContract];
        uint256 minterAllowance = minterAllowances[stablecoinContract][msg.sender];
        require(minterAllowance >= amount, MinterAllowanceExceeded());
        require(mintTxnLimit >= amount, MintTxnLimitExceeded());

        minterAllowances[stablecoinContract][msg.sender] -= amount;

        _mint(stablecoinContract, to, amount);
    }

    function _mint(address stablecoinContract, address to, uint256 amount) internal {
        require(amount <= ABSOLUTE_MAX, AmountExceedsAbsoluteMax());
        _checkPrecision(stablecoinContract);
        _requireStablecoinNotPaused(stablecoinContract);

        if (stablecoinContract == RESERVE_LEDGER_TOKEN) {
            ITIP20(RESERVE_LEDGER_TOKEN).mint(to, amount);
        } else {
            address reserveStore = _getOrCreateReserveStore(stablecoinContract);

            // Mint reserve tokens to ReserveStore
            ITIP20(RESERVE_LEDGER_TOKEN).mint(reserveStore, amount);

            // Mint stablecoins to recipient
            ITIP20(stablecoinContract).mint(to, amount);
        }

        emit Mint(msg.sender, stablecoinContract, to, amount);
    }

    function _burn(address stablecoinContract, uint256 amount) internal {
        require(amount > 0, AmountCannotBeZero());
        IERC20(stablecoinContract).safeTransferFrom(msg.sender, address(this), amount);
        _checkPrecision(stablecoinContract);
        _requireStablecoinNotPaused(stablecoinContract);

        if (stablecoinContract == RESERVE_LEDGER_TOKEN) {
            ITIP20(RESERVE_LEDGER_TOKEN).burn(amount);
        } else {
            address reserveStore = _getOrCreateReserveStore(stablecoinContract);

            ITIP20(stablecoinContract).burn(amount);
            // Transfer reserve tokens from ReserveStore to this contract and burn them
            IERC20(RESERVE_LEDGER_TOKEN).safeTransferFrom(reserveStore, address(this), amount);
            ITIP20(RESERVE_LEDGER_TOKEN).burn(amount);
        }

        emit Burn(msg.sender, stablecoinContract, amount);
    }

    function _checkPrecision(address stablecoinContract) internal {
        uint256 reserveLedgerPrecision = ITIP20(RESERVE_LEDGER_TOKEN).decimals();
        uint256 stablecoinPrecision = ITIP20(stablecoinContract).decimals();
        require(
            reserveLedgerPrecision == stablecoinPrecision,
            PrecisionMismatch(reserveLedgerPrecision, stablecoinPrecision)
        );
    }

    function _requireStablecoinNotPaused(address stablecoinContract) internal view {
        require(!stablecoinIsPaused[stablecoinContract], StablecoinPaused());
    }

    function _requireStablecoinPaused(address stablecoinContract) internal view {
        require(stablecoinIsPaused[stablecoinContract], StablecoinNotPaused());
    }

    /**
     * @dev Whether `account` is on the Seizure Wallet list. TIP-20 coins check transfers against
     * TIP-403, so the list lives there. Reverts with {ISeize-InvalidSeizureWalletList} if the list
     * authorizes this controller itself: a whitelist of Bridge-held Seizure Wallets never contains
     * it, while the built-in allow-all policy (1) and every blacklist-type list authorize it by
     * default. Runs on every seize, so it also catches a list edited later.
     */
    function _isSeizureWallet(address account) internal view returns (bool) {
        uint64 listId = seizureWalletPolicyId;
        require(
            !StdPrecompiles.TIP403_REGISTRY.isAuthorized(listId, address(this)),
            InvalidSeizureWalletList(address(StdPrecompiles.TIP403_REGISTRY), listId)
        );

        return StdPrecompiles.TIP403_REGISTRY.isAuthorized(listId, account);
    }

    /// @dev Whether `holder` is frozen. TIP-20 has no `isBlocked`; a holder is frozen when the
    /// coin's own TIP-403 transfer policy does not authorize it as a sender. Under a TIP-1015
    /// compound policy only the sender policy counts: a holder blocked only from receiving can
    /// still move its coins, so it is not frozen.
    function _isHolderBlocked(address stablecoinContract, address holder)
        internal
        view
        returns (bool)
    {
        uint64 transferPolicyId = ITIP20(stablecoinContract).transferPolicyId();
        return !StdPrecompiles.TIP403_REGISTRY.isAuthorizedSender(transferPolicyId, holder);
    }

    /**
     * @dev Moves the coins for {seize}. Burns from the holder with `burnAt` and re-mints with the
     * coin's own `mint`. Never uses {_mint}: that path also mints reserve ledger tokens into the
     * reserve store, which would add backing that does not exist. Burning first means the re-mint
     * can never exceed the coin's supply cap, which TIP-20 does not allow below current supply.
     *
     * `burnAt` requires an unpaused coin, so a paused coin is unpaused for the duration and
     * re-paused before returning. `burnAt` does not check the transfer policy, which is why
     * {seize} checks the freeze itself.
     */
    function _executeSeize(address stablecoinContract, address from, address to, uint256 amount)
        internal
    {
        ITIP20 stablecoin = ITIP20(stablecoinContract);

        bool wasPaused = stablecoin.paused();
        if (wasPaused) {
            stablecoin.unpause();
        }

        stablecoin.burnAt(from, amount);
        stablecoin.mint(to, amount);

        if (wasPaused) {
            stablecoin.pause();
        }
    }

    /// @inheritdoc IdempotencyKeys
    function _setIdempotencyKeyRegistry(IIdempotencyKeyRegistry _registry) internal override {
        idempotencyKeyRegistry = _registry;
    }

    /// @inheritdoc IdempotencyKeys
    function _idempotencyKeyRegistry() internal view override returns (IIdempotencyKeyRegistry) {
        return idempotencyKeyRegistry;
    }

}
