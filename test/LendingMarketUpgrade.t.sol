// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";

import {LendingMarket} from "../src/LendingMarket.sol";
import {LendingMarketOriginal} from "../src/LendingMarketOriginal.sol";
import {TransparentUpgradeableProxy} from "../src/TransparentUpgradeableProxy.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockOracle} from "../src/mocks/MockOracle.sol";

/**
 * @notice Stretch item from the brief: exercise a real proxy upgrade with seeded user state.
 *
 *         Flow:
 *           1. Deploy a proxy whose implementation is `LendingMarketOriginal` (pre-fix layout).
 *           2. Seed supplier / borrower balances and let interest accrue so indices move off 1e18.
 *           3. Snapshot all live-relevant storage (balances, totals, indices, wiring, params).
 *           4. `upgradeTo` the fixed `LendingMarket` implementation.
 *           5. Assert every snapshot is byte-identical, new slots default to zero, and post-upgrade
 *              paths (including reserve factor) work without rewriting existing balances.
 */
contract LendingMarketUpgradeTest is Test {
    uint256 internal constant FACTOR = 1e18;
    uint256 internal constant RATE_PER_SECOND = uint256(0.05e18) / 365 days;

    address internal admin = makeAddr("admin");
    address internal guardian = makeAddr("guardian");
    address internal supplier = makeAddr("supplier");
    address internal borrower = makeAddr("borrower");

    MockERC20 internal base;
    MockERC20 internal weth;
    MockOracle internal oracle;

    TransparentUpgradeableProxy internal proxy;
    LendingMarketOriginal internal originalImpl;
    LendingMarket internal market; // typed against the *new* ABI; points at the proxy throughout

    function setUp() public {
        base = new MockERC20("Base USD", "bUSD", 18);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        oracle = new MockOracle(2_000e18);

        originalImpl = new LendingMarketOriginal();
        bytes memory initData = abi.encodeCall(
            LendingMarketOriginal.initialize,
            (admin, guardian, address(oracle), address(base), address(weth), 0.80e18, 1.10e18, RATE_PER_SECOND)
        );
        proxy = new TransparentUpgradeableProxy(address(originalImpl), admin, initData);

        // Talk to the proxy through the post-upgrade ABI where possible; pre-upgrade calls that
        // only exist on the original still go through the same address (delegatecall).
        market = LendingMarket(address(proxy));
    }

    function test_upgradePreservesSeededStateAndEnablesNewFeatures() public {
        // --- seed live-like state against the ORIGINAL implementation ---
        base.mint(supplier, 1_000_000e18);
        vm.startPrank(supplier);
        base.approve(address(proxy), type(uint256).max);
        LendingMarketOriginal(address(proxy)).supply(1_000_000e18);
        vm.stopPrank();

        weth.mint(borrower, 10e18);
        vm.startPrank(borrower);
        weth.approve(address(proxy), type(uint256).max);
        LendingMarketOriginal(address(proxy)).supplyCollateral(10e18);
        LendingMarketOriginal(address(proxy)).borrow(10_000e18);
        vm.stopPrank();

        // Move indices off their 1e18 genesis values so the upgrade isn't a no-op on accrual state.
        vm.warp(block.timestamp + 30 days);
        oracle.setPrice(2_000e18); // refresh freshness for post-upgrade oracle checks
        LendingMarketOriginal(address(proxy)).accrueInterest();

        // --- snapshot everything that must survive the upgrade ---
        Snapshot memory before_ = _snapshot();

        assertEq(proxy.implementation(), address(originalImpl));
        assertGt(before_.baseBorrowIndex, FACTOR);
        assertGt(before_.baseSupplyIndex, FACTOR);
        assertGt(before_.borrowerDebt, 10_000e18);
        assertEq(before_.supplierPrincipal, before_.totalSupplyPrincipal);
        assertEq(before_.borrowerCollateral, 10e18);

        // --- upgrade: deploy new impl, point the proxy at it ---
        LendingMarket newImpl = new LendingMarket();
        vm.prank(admin);
        proxy.upgradeTo(address(newImpl));

        assertEq(proxy.implementation(), address(newImpl));

        // --- existing storage must be byte-identical ---
        Snapshot memory after_ = _snapshot();
        _assertSnapshotEq(before_, after_);

        // Appended slots must come up as their Solidity zero defaults (no migration needed).
        assertEq(market.reserveFactor(), 0);
        assertEq(market.reserves(), 0);

        // Post-upgrade behaviour: supplier can still withdraw, new reserve factor path works,
        // and a corrected liquidation converts through price instead of seizing everything.
        uint256 supplierBalBefore = base.balanceOf(supplier);
        vm.prank(supplier);
        market.withdraw(1_000e18);
        assertEq(base.balanceOf(supplier), supplierBalBefore + 1_000e18);

        vm.prank(admin);
        market.setReserveFactor(0.20e18);
        assertEq(market.reserveFactor(), 0.20e18);

        // Drop the oracle so the position is unhealthy, then liquidate a small repay — seized
        // collateral must be price-converted (~repay * 1.10 / price), not the pre-fix bug.
        oracle.setPrice(1_000e18);
        assertFalse(market.isHealthy(borrower));

        address liquidator = makeAddr("liquidator");
        base.mint(liquidator, 1_000e18);
        vm.startPrank(liquidator);
        base.approve(address(market), 1_000e18);
        market.liquidate(borrower, 1_000e18);
        vm.stopPrank();

        // 1_000e18 * 1.10e18 / 1_000e18 = 1.1 WETH
        assertApproxEqAbs(weth.balanceOf(liquidator), 1.1e18, 0.001e18);
        assertLt(weth.balanceOf(liquidator), before_.borrowerCollateral);
    }

    function test_upgradeRejectsNonAdmin() public {
        LendingMarket newImpl = new LendingMarket();
        vm.expectRevert("not proxy admin");
        proxy.upgradeTo(address(newImpl));
    }

    // -------------------------------------------------------------------------------------------
    // Snapshot helpers
    // -------------------------------------------------------------------------------------------

    struct Snapshot {
        address admin_;
        address pauseGuardian_;
        address oracle_;
        address baseToken_;
        address collateralToken_;
        uint256 baseBorrowIndex;
        uint256 baseSupplyIndex;
        uint256 lastAccrualTime;
        uint256 totalSupplyPrincipal;
        uint256 totalBorrowPrincipal;
        uint256 totalCollateral;
        uint256 collateralFactor;
        uint256 liquidationIncentive;
        uint256 borrowRatePerSecond;
        bool paused;
        uint256 supplierPrincipal;
        uint256 supplierBalance;
        uint256 borrowerPrincipal;
        uint256 borrowerDebt;
        uint256 borrowerCollateral;
        uint256 baseHeld;
        uint256 collateralHeld;
    }

    function _snapshot() internal view returns (Snapshot memory s) {
        s.admin_ = market.admin();
        s.pauseGuardian_ = market.pauseGuardian();
        s.oracle_ = address(market.oracle());
        s.baseToken_ = address(market.baseToken());
        s.collateralToken_ = address(market.collateralToken());
        s.baseBorrowIndex = market.baseBorrowIndex();
        s.baseSupplyIndex = market.baseSupplyIndex();
        s.lastAccrualTime = market.lastAccrualTime();
        s.totalSupplyPrincipal = market.totalSupplyPrincipal();
        s.totalBorrowPrincipal = market.totalBorrowPrincipal();
        s.totalCollateral = market.totalCollateral();
        s.collateralFactor = market.collateralFactor();
        s.liquidationIncentive = market.liquidationIncentive();
        s.borrowRatePerSecond = market.borrowRatePerSecond();
        s.paused = market.paused();
        s.supplierPrincipal = market.supplyPrincipal(supplier);
        s.supplierBalance = market.supplyBalanceOf(supplier);
        s.borrowerPrincipal = market.borrowPrincipal(borrower);
        s.borrowerDebt = market.borrowBalanceOf(borrower);
        s.borrowerCollateral = market.collateralBalance(borrower);
        s.baseHeld = base.balanceOf(address(proxy));
        s.collateralHeld = weth.balanceOf(address(proxy));
    }

    function _assertSnapshotEq(Snapshot memory a, Snapshot memory b) internal pure {
        assertEq(a.admin_, b.admin_);
        assertEq(a.pauseGuardian_, b.pauseGuardian_);
        assertEq(a.oracle_, b.oracle_);
        assertEq(a.baseToken_, b.baseToken_);
        assertEq(a.collateralToken_, b.collateralToken_);
        assertEq(a.baseBorrowIndex, b.baseBorrowIndex);
        assertEq(a.baseSupplyIndex, b.baseSupplyIndex);
        assertEq(a.lastAccrualTime, b.lastAccrualTime);
        assertEq(a.totalSupplyPrincipal, b.totalSupplyPrincipal);
        assertEq(a.totalBorrowPrincipal, b.totalBorrowPrincipal);
        assertEq(a.totalCollateral, b.totalCollateral);
        assertEq(a.collateralFactor, b.collateralFactor);
        assertEq(a.liquidationIncentive, b.liquidationIncentive);
        assertEq(a.borrowRatePerSecond, b.borrowRatePerSecond);
        assertEq(a.paused, b.paused);
        assertEq(a.supplierPrincipal, b.supplierPrincipal);
        assertEq(a.supplierBalance, b.supplierBalance);
        assertEq(a.borrowerPrincipal, b.borrowerPrincipal);
        assertEq(a.borrowerDebt, b.borrowerDebt);
        assertEq(a.borrowerCollateral, b.borrowerCollateral);
        assertEq(a.baseHeld, b.baseHeld);
        assertEq(a.collateralHeld, b.collateralHeld);
    }
}
