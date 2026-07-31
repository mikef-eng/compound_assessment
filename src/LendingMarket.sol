// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "./interfaces/IERC20.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";

/**
 * @title LendingMarket
 * @notice Single-collateral money market. Suppliers deposit the base asset and earn interest;
 *         borrowers post collateral and draw the base asset against it. Balances are tracked as
 *         principal and scaled by a pair of global indices that advance with accrued interest.
 *
 * @dev This contract is deployed behind a TransparentUpgradeableProxy. Live markets hold real
 *      user balances in the storage layout below.
 *
 *      Scaling: all values are 1e18-fixed-point unless stated otherwise. Collateral prices are
 *      quoted by the oracle in base-asset terms, also 1e18.
 */
contract LendingMarket {
    // -------------------------------------------------------------------------------------------
    // Errors
    // -------------------------------------------------------------------------------------------

    error NotAdmin();
    error NotGuardian();
    error MarketPaused();
    error AlreadyInitialized();
    error ZeroAmount();
    error ZeroAddress();
    error InsufficientBalance();
    error InsufficientCollateral();
    error Undercollateralized();
    error BorrowerIsHealthy();
    error CollateralFactorTooHigh();
    error LiquidationIncentiveTooLow();
    error LiquidationIncentiveTooHigh();
    error BorrowRateTooHigh();
    error InvalidPrice();
    error StalePrice();
    error ZeroReceived();
    error TransferFailed();
    error ReentrantCall();
    error ReserveFactorTooHigh();
    error InsufficientReserves();
    error InsufficientLiquidity();

    // -------------------------------------------------------------------------------------------
    // Constants
    // -------------------------------------------------------------------------------------------

    uint256 internal constant FACTOR = 1e18;

    /// @notice Oracle answers older than this are rejected rather than trusted. See VULN-04.
    uint256 public constant MAX_PRICE_STALENESS = 1 hours;

    /// @notice Sanity ceiling for `setParameters`/`initialize`; bounds the blast radius of a
    ///         governance mistake. See VULN-09.
    uint256 public constant MAX_LIQUIDATION_INCENTIVE = 1.5e18; // 150% cap
    uint256 public constant MAX_BORROW_RATE_PER_SECOND = uint256(2e18) / 365 days; // ~200% APR cap

    /// @dev Reentrancy lock sentinel values. Using 1/2 instead of 0/1 means the lock never rests
    ///      at zero after its first use, so every guarded call after that pays for a cheap
    ///      nonzero-to-nonzero SSTORE instead of a fresh, expensive zero-to-nonzero one. See
    ///      GAS-01 in findings/gas-optimization-suggestions.md.
    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED = 2;

    // -------------------------------------------------------------------------------------------
    // Storage
    // -------------------------------------------------------------------------------------------

    // --- roles and wiring ---
    address public admin;
    address public pauseGuardian;
    IPriceOracle public oracle;
    IERC20 public baseToken;
    IERC20 public collateralToken;

    // --- accrual state ---
    uint256 public baseBorrowIndex;
    uint256 public baseSupplyIndex;
    uint256 public lastAccrualTime;

    // --- market totals (principal terms) ---
    uint256 public totalSupplyPrincipal;
    uint256 public totalBorrowPrincipal;
    uint256 public totalCollateral;

    // --- risk parameters ---
    uint256 public collateralFactor;
    uint256 public liquidationIncentive;
    uint256 public borrowRatePerSecond;

    // --- per-account state ---
    mapping(address => uint256) public supplyPrincipal;
    mapping(address => uint256) public borrowPrincipal;
    mapping(address => uint256) public collateralBalance;

    // --- circuit breaker ---
    bool public paused;

    bool private _initialized;

    // --- reentrancy guard (VULN-07) ---
    // Appended at the end of the existing layout so the live proxy's storage stays compatible.
    // Zero-initialized on already-initialized markets; the modifier below treats 0 the same as
    // _NOT_ENTERED, so it self-heals to the 1/2 sentinel scheme on first use with no migration
    // step, and (unlike a 0/1 scheme) never returns to the zero default again after that — every
    // lock/unlock after the first call is a cheap nonzero-to-nonzero SSTORE instead of repeatedly
    // paying for a fresh zero-to-nonzero write. See GAS-01 in findings/gas-optimization-suggestions.md.
    uint256 private _reentrancyLock;

    // --- reserve factor ---
    // Also appended at the end of the layout. Both default to zero, so already-listed markets
    // are completely unaffected until governance opts in via setReserveFactor(). `reserves` is
    // an accrued claim in present-value base-asset terms, not a segregated cash balance — see
    // withdrawReserves() and the README for what that implies about insufficient liquidity.
    uint256 public reserveFactor;
    uint256 public reserves;

    // -------------------------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------------------------

    event Supply(address indexed account, uint256 amount);
    event Withdraw(address indexed account, uint256 amount);
    event SupplyCollateral(address indexed account, uint256 amount);
    event WithdrawCollateral(address indexed account, uint256 amount);
    event Borrow(address indexed account, uint256 amount);
    event Repay(address indexed account, uint256 amount);
    event Liquidate(address indexed liquidator, address indexed borrower, uint256 repaid, uint256 seized);
    event OracleUpdated(address indexed newOracle);
    event ParametersUpdated(uint256 collateralFactor, uint256 liquidationIncentive, uint256 borrowRate);
    event PausedSet(bool paused);
    event ReserveFactorUpdated(uint256 reserveFactor);
    event ReservesWithdrawn(address indexed to, uint256 amount);

    // -------------------------------------------------------------------------------------------
    // Modifiers
    // -------------------------------------------------------------------------------------------

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    modifier onlyGuardian() {
        if (msg.sender != pauseGuardian && msg.sender != admin) revert NotGuardian();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert MarketPaused();
        _;
    }

    /// @notice Blocks reentrant calls into any guarded function. See VULN-07.
    modifier nonReentrant() {
        if (_reentrancyLock == _ENTERED) revert ReentrantCall();
        _reentrancyLock = _ENTERED;
        _;
        _reentrancyLock = _NOT_ENTERED;
    }

    // -------------------------------------------------------------------------------------------
    // Initialization
    // -------------------------------------------------------------------------------------------

    function initialize(
        address admin_,
        address pauseGuardian_,
        address oracle_,
        address baseToken_,
        address collateralToken_,
        uint256 collateralFactor_,
        uint256 liquidationIncentive_,
        uint256 borrowRatePerSecond_
    ) external {
        if (_initialized) revert AlreadyInitialized();
        _initialized = true;

        // VULN-08: mirror setParameters()'s validation so a deploy-time mistake can't brick the
        // market at genesis with no on-chain guard.
        if (admin_ == address(0)) revert ZeroAddress();
        if (pauseGuardian_ == address(0)) revert ZeroAddress();
        if (oracle_ == address(0)) revert ZeroAddress();
        if (baseToken_ == address(0)) revert ZeroAddress();
        if (collateralToken_ == address(0)) revert ZeroAddress();
        if (collateralFactor_ > FACTOR) revert CollateralFactorTooHigh();
        if (liquidationIncentive_ < FACTOR) revert LiquidationIncentiveTooLow();
        if (liquidationIncentive_ > MAX_LIQUIDATION_INCENTIVE) revert LiquidationIncentiveTooHigh();
        if (borrowRatePerSecond_ > MAX_BORROW_RATE_PER_SECOND) revert BorrowRateTooHigh();

        admin = admin_;
        pauseGuardian = pauseGuardian_;
        oracle = IPriceOracle(oracle_);
        baseToken = IERC20(baseToken_);
        collateralToken = IERC20(collateralToken_);

        collateralFactor = collateralFactor_;
        liquidationIncentive = liquidationIncentive_;
        borrowRatePerSecond = borrowRatePerSecond_;

        baseBorrowIndex = FACTOR;
        baseSupplyIndex = FACTOR;
        lastAccrualTime = block.timestamp;
    }

    // -------------------------------------------------------------------------------------------
    // Interest accrual
    // -------------------------------------------------------------------------------------------

    /// @notice Advances both indices to the current block timestamp.
    /// @dev Reserve factor: a `reserveFactor` share of accrued borrower interest is diverted to
    ///      `reserves` instead of `baseSupplyIndex`. Borrowers always pay the full accrued
    ///      interest (`baseBorrowIndex` growth is unaffected); only the split between suppliers
    ///      and the protocol changes. `reserveShare` truncates down, and `supplierShare` absorbs
    ///      the remainder, so `supplierShare + reserveShare == totalInterestAccrued` always holds
    ///      exactly — no value is created or destroyed, and rounding dust favors suppliers, never
    ///      the protocol. When `reserveFactor == 0` (the default), this is byte-for-byte the
    ///      original behavior.
    function accrueInterest() public {
        uint256 elapsed = block.timestamp - lastAccrualTime;
        if (elapsed == 0) return;

        uint256 interest = borrowRatePerSecond * elapsed;

        uint256 borrowsBefore = presentValueBorrow(totalBorrowPrincipal);
        uint256 suppliesBefore = presentValueSupply(totalSupplyPrincipal);

        // VULN-10: only grow the borrow index when there is outstanding debt to
        // accrue interest on. Growing it unconditionally let it drift upward during long
        // borrow-free periods with nothing backing that growth, which could eventually round small
        // `_principalForBorrow` amounts down to zero principal while still paying out real tokens.
        if (totalBorrowPrincipal > 0) {
            baseBorrowIndex += (baseBorrowIndex * interest) / FACTOR;
        }

        uint256 totalInterestAccrued = (borrowsBefore * interest) / FACTOR;
        uint256 reserveShare = (totalInterestAccrued * reserveFactor) / FACTOR;

        if (suppliesBefore > 0) {
            uint256 supplierShare = totalInterestAccrued - reserveShare;
            baseSupplyIndex += (baseSupplyIndex * supplierShare) / suppliesBefore;
        }

        reserves += reserveShare;

        lastAccrualTime = block.timestamp;
    }

    // -------------------------------------------------------------------------------------------
    // Supplier actions
    // -------------------------------------------------------------------------------------------

    function supply(uint256 amount) external whenNotPaused nonReentrant {
        if (amount == 0) revert ZeroAmount();
        accrueInterest();

        // VULN-07: effects before the external interaction.
        uint256 principal = _principalForSupply(amount);
        supplyPrincipal[msg.sender] += principal;
        totalSupplyPrincipal += principal;

        _safeTransferFrom(baseToken, msg.sender, address(this), amount);

        emit Supply(msg.sender, amount);
    }

    function withdraw(uint256 amount) external whenNotPaused nonReentrant {
        if (amount == 0) revert ZeroAmount();
        accrueInterest();

        uint256 principal = _principalForSupply(amount);
        if (supplyPrincipal[msg.sender] < principal) revert InsufficientBalance();
        // VULN-11: fail with a clear, dedicated error instead of letting the
        // token transfer below revert for an unrelated reason when idle liquidity is exhausted
        // (e.g. most of the pool is out on loan).
        if (amount > baseToken.balanceOf(address(this))) revert InsufficientLiquidity();

        supplyPrincipal[msg.sender] -= principal;
        totalSupplyPrincipal -= principal;

        _safeTransfer(baseToken, msg.sender, amount);

        emit Withdraw(msg.sender, amount);
    }

    // -------------------------------------------------------------------------------------------
    // Borrower actions
    // -------------------------------------------------------------------------------------------

    function supplyCollateral(uint256 amount) external whenNotPaused nonReentrant {
        if (amount == 0) revert ZeroAmount();

        // VULN-02: credit only what actually arrived, not the caller-supplied amount. Required
        // for fee-on-transfer collateral (e.g. STRM, see script/Deploy.s.sol) where the contract
        // receives less than `amount`.
        uint256 balanceBefore = collateralToken.balanceOf(address(this));
        _safeTransferFrom(collateralToken, msg.sender, address(this), amount);
        uint256 received = collateralToken.balanceOf(address(this)) - balanceBefore;
        if (received == 0) revert ZeroReceived();

        collateralBalance[msg.sender] += received;
        totalCollateral += received;

        emit SupplyCollateral(msg.sender, received);
    }

    function withdrawCollateral(uint256 amount) external whenNotPaused nonReentrant {
        if (amount == 0) revert ZeroAmount();
        // VULN-06: accrue before evaluating health, matching borrow()/liquidate(), so the check
        // below never runs against stale (understated) debt.
        accrueInterest();
        if (collateralBalance[msg.sender] < amount) revert InsufficientCollateral();

        collateralBalance[msg.sender] -= amount;
        totalCollateral -= amount;

        if (!isHealthy(msg.sender)) revert Undercollateralized();

        _safeTransfer(collateralToken, msg.sender, amount);

        emit WithdrawCollateral(msg.sender, amount);
    }

    function borrow(uint256 amount) external whenNotPaused nonReentrant {
        if (amount == 0) revert ZeroAmount();
        accrueInterest();

        // VULN-11: same rationale as withdraw() — surface a clear, dedicated
        // error instead of an opaque transfer failure when the contract doesn't hold enough base
        // asset to cover the borrow.
        if (amount > baseToken.balanceOf(address(this))) revert InsufficientLiquidity();

        uint256 principal = _principalForBorrow(amount);
        borrowPrincipal[msg.sender] += principal;
        totalBorrowPrincipal += principal;

        if (!isHealthy(msg.sender)) revert Undercollateralized();

        _safeTransfer(baseToken, msg.sender, amount);

        emit Borrow(msg.sender, amount);
    }

    function repay(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        accrueInterest();

        uint256 owed = borrowBalanceOf(msg.sender);
        if (amount > owed) amount = owed;

        uint256 principal = _principalForBorrow(amount);

        // VULN-07: effects before the external interaction.
        borrowPrincipal[msg.sender] -= principal;
        totalBorrowPrincipal -= principal;

        _safeTransferFrom(baseToken, msg.sender, address(this), amount);

        emit Repay(msg.sender, amount);
    }

    // -------------------------------------------------------------------------------------------
    // Liquidation
    // -------------------------------------------------------------------------------------------

    /**
     * @notice Repays part of an unhealthy borrower's debt in exchange for their collateral,
     *         plus the liquidation incentive.
     * @param borrower the account being liquidated
     * @param repayAmount how much of the borrower's debt the liquidator is repaying
     */
    function liquidate(address borrower, uint256 repayAmount) external whenNotPaused nonReentrant {
        if (repayAmount == 0) revert ZeroAmount();
        accrueInterest();

        if (isHealthy(borrower)) revert BorrowerIsHealthy();

        uint256 owed = borrowBalanceOf(borrower);
        if (repayAmount > owed) repayAmount = owed;

        // VULN-01: the incentivized repay value is denominated in base-asset terms; it must be
        // converted through the oracle price to collateral units before being paid out. Without
        // this, `seizeAmount` was off by orders of magnitude for any market priced away from 1:1.
        uint256 price = getPrice();
        uint256 seizeValueInBase = (repayAmount * liquidationIncentive) / FACTOR;
        uint256 seizeAmount = (seizeValueInBase * FACTOR) / price;

        if (seizeAmount > collateralBalance[borrower]) {
            seizeAmount = collateralBalance[borrower];
        }

        uint256 principal = _principalForBorrow(repayAmount);
        borrowPrincipal[borrower] -= principal;
        totalBorrowPrincipal -= principal;

        collateralBalance[borrower] -= seizeAmount;
        totalCollateral -= seizeAmount;

        _safeTransferFrom(baseToken, msg.sender, address(this), repayAmount);
        _safeTransfer(collateralToken, msg.sender, seizeAmount);

        emit Liquidate(msg.sender, borrower, repayAmount, seizeAmount);
    }

    // -------------------------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------------------------

    function borrowBalanceOf(address account) public view returns (uint256) {
        return presentValueBorrow(borrowPrincipal[account]);
    }

    function supplyBalanceOf(address account) public view returns (uint256) {
        return presentValueSupply(supplyPrincipal[account]);
    }

    function presentValueBorrow(uint256 principal) public view returns (uint256) {
        return (principal * baseBorrowIndex) / FACTOR;
    }

    function presentValueSupply(uint256 principal) public view returns (uint256) {
        return (principal * baseSupplyIndex) / FACTOR;
    }

    /// @notice Fraction of supplied base currently borrowed, 1e18 scaled.
    /// @dev Multiplication is applied before the division so the 1e18 scale survives; the
    ///      intermediate cannot realistically overflow at supported market sizes.
    function utilization() public view returns (uint256) {
        uint256 supplied = presentValueSupply(totalSupplyPrincipal);
        if (supplied == 0) return 0;
        return (presentValueBorrow(totalBorrowPrincipal) * FACTOR) / supplied;
    }

    /// @notice True when the account's borrowing power covers its debt.
    function isHealthy(address account) public view returns (bool) {
        uint256 debt = borrowBalanceOf(account);
        if (debt == 0) return true;

        uint256 collateralValue = (collateralBalance[account] * getPrice()) / FACTOR;
        uint256 borrowingPower = (collateralValue * collateralFactor) / FACTOR;

        return borrowingPower >= debt;
    }

    /// @notice Collateral price in base-asset terms, 1e18 scaled.
    /// @dev VULN-04: rejects non-positive answers and answers older than `MAX_PRICE_STALENESS`
    ///      instead of trusting whatever the oracle last reported.
    function getPrice() public view returns (uint256) {
        (, int256 answer,, uint256 updatedAt,) = oracle.latestRoundData();
        if (answer <= 0) revert InvalidPrice();
        // Intentional: this *is* the staleness check (VULN-04). A ~1 hour window makes the few
        // seconds of validator timestamp drift irrelevant.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp - updatedAt > MAX_PRICE_STALENESS) revert StalePrice();
        // Safe: `answer > 0` was just checked above, so the int256 -> uint256 cast cannot wrap.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(answer);
    }

    // -------------------------------------------------------------------------------------------
    // Internal accounting helpers
    // -------------------------------------------------------------------------------------------

    function _principalForBorrow(uint256 amount) internal view returns (uint256) {
        return (amount * FACTOR) / baseBorrowIndex;
    }

    function _principalForSupply(uint256 amount) internal view returns (uint256) {
        return (amount * FACTOR) / baseSupplyIndex;
    }

    // -------------------------------------------------------------------------------------------
    // Safe ERC20 helpers (VULN-05)
    // -------------------------------------------------------------------------------------------

    /// @dev Treats a revert, a `false` return, and any return data that doesn't decode to `true`
    ///      as failure. Also tolerates tokens that return no data at all (e.g. USDT-style).
    function _safeTransfer(IERC20 token, address to, uint256 amount) internal {
        (bool ok, bytes memory data) =
            address(token).call(abi.encodeWithSelector(token.transfer.selector, to, amount));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    function _safeTransferFrom(IERC20 token, address from, address to, uint256 amount) internal {
        (bool ok, bytes memory data) =
            address(token).call(abi.encodeWithSelector(token.transferFrom.selector, from, to, amount));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }

    // -------------------------------------------------------------------------------------------
    // Administration
    // -------------------------------------------------------------------------------------------

    /// @dev VULN-03: restricted to onlyAdmin. The pause guardian's remit is stopping the market
    ///      via setPaused; it must not be able to repoint the price oracle.
    function setOracle(address newOracle) external onlyAdmin {
        if (newOracle == address(0)) revert ZeroAddress();
        oracle = IPriceOracle(newOracle);
        emit OracleUpdated(newOracle);
    }

    function setParameters(uint256 collateralFactor_, uint256 liquidationIncentive_, uint256 borrowRatePerSecond_)
        external
        onlyAdmin
    {
        if (collateralFactor_ > FACTOR) revert CollateralFactorTooHigh();
        if (liquidationIncentive_ < FACTOR) revert LiquidationIncentiveTooLow();
        // VULN-09: sanity ceilings so a governance mistake can't force full-collateral seizures
        // or runaway index growth.
        if (liquidationIncentive_ > MAX_LIQUIDATION_INCENTIVE) revert LiquidationIncentiveTooHigh();
        if (borrowRatePerSecond_ > MAX_BORROW_RATE_PER_SECOND) revert BorrowRateTooHigh();

        accrueInterest();

        collateralFactor = collateralFactor_;
        liquidationIncentive = liquidationIncentive_;
        borrowRatePerSecond = borrowRatePerSecond_;

        emit ParametersUpdated(collateralFactor_, liquidationIncentive_, borrowRatePerSecond_);
    }

    /// @notice Sets the share of accrued borrower interest routed to the protocol reserve
    ///         instead of suppliers. 1e18 scaled, capped at 100%. Defaults to zero, so this must
    ///         be called explicitly before any market is affected.
    function setReserveFactor(uint256 reserveFactor_) external onlyAdmin {
        if (reserveFactor_ > FACTOR) revert ReserveFactorTooHigh();

        accrueInterest();

        reserveFactor = reserveFactor_;
        emit ReserveFactorUpdated(reserveFactor_);
    }

    /// @notice Pays out accrued protocol reserves.
    /// @dev `reserves` is an accrued claim, not a segregated cash balance (see README), so two
    ///      distinct failure modes are possible: `amount` exceeds what has accrued
    ///      (`InsufficientReserves`), or it exceeds what the contract currently holds because
    ///      liquidity is out on loan (`InsufficientLiquidity`).
    function withdrawReserves(address to, uint256 amount) external onlyAdmin nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();

        accrueInterest();

        if (amount > reserves) revert InsufficientReserves();
        if (amount > baseToken.balanceOf(address(this))) revert InsufficientLiquidity();

        reserves -= amount;
        _safeTransfer(baseToken, to, amount);

        emit ReservesWithdrawn(to, amount);
    }

    function setPaused(bool paused_) external onlyGuardian {
        paused = paused_;
        emit PausedSet(paused_);
    }

    function setAdmin(address newAdmin) external onlyAdmin {
        if (newAdmin == address(0)) revert ZeroAddress();
        admin = newAdmin;
    }
}
