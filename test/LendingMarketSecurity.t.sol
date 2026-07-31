// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";

import {LendingMarket} from "../src/LendingMarket.sol";
import {TransparentUpgradeableProxy} from "../src/TransparentUpgradeableProxy.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {FeeOnTransferERC20} from "../src/mocks/FeeOnTransferERC20.sol";
import {FalseReturningERC20} from "../src/mocks/FalseReturningERC20.sol";
import {ReentrantERC20} from "../src/mocks/ReentrantERC20.sol";
import {MockOracle} from "../src/mocks/MockOracle.sol";

/**
 * @notice Regression tests for every finding in findings/sonnet-5-vulnerability-scan.md
 *         (VULN-01..09), plus two more (VULN-10, VULN-11) surfaced by the Composer 2.5 review in
 *         findings/composer-2.5-vulnerability-scan.md. Each test is written to fail against the
 *         original, unfixed LendingMarket and pass against the fixed one. testFuzz_vuln01_* is the
 *         fuzz test required by the brief.
 */
contract LendingMarketSecurityTest is Test {
    uint256 internal constant FACTOR = 1e18;
    uint256 internal constant RATE_PER_SECOND = uint256(0.05e18) / 365 days;

    address internal admin = makeAddr("admin");
    address internal guardian = makeAddr("guardian");
    address internal supplier = makeAddr("supplier");
    address internal borrower = makeAddr("borrower");
    address internal liquidator = makeAddr("liquidator");
    address internal attacker = makeAddr("attacker");

    MockERC20 internal base;
    MockERC20 internal weth;
    MockOracle internal wethOracle;

    LendingMarket internal market;

    function setUp() public {
        base = new MockERC20("Base USD", "bUSD", 18);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        wethOracle = new MockOracle(2_000e18);

        market = _deployMarket(admin, guardian, address(wethOracle), address(base), address(weth), 0.80e18, 1.10e18);

        base.mint(supplier, 1_000_000e18);
        vm.startPrank(supplier);
        base.approve(address(market), type(uint256).max);
        market.supply(1_000_000e18);
        vm.stopPrank();
    }

    function _deployMarket(
        address admin_,
        address guardian_,
        address oracle_,
        address baseToken_,
        address collateralToken_,
        uint256 collateralFactor_,
        uint256 liquidationIncentive_
    ) internal returns (LendingMarket) {
        LendingMarket impl = new LendingMarket();
        bytes memory initData = abi.encodeCall(
            LendingMarket.initialize,
            (admin_, guardian_, oracle_, baseToken_, collateralToken_, collateralFactor_, liquidationIncentive_, RATE_PER_SECOND)
        );
        return LendingMarket(address(new TransparentUpgradeableProxy(address(impl), admin_, initData)));
    }

    function _postCollateral(address who, uint256 amount) internal {
        weth.mint(who, amount);
        vm.startPrank(who);
        weth.approve(address(market), type(uint256).max);
        market.supplyCollateral(amount);
        vm.stopPrank();
    }

    // =============================================================================================
    // VULN-01 — liquidate() must convert through the oracle price
    // =============================================================================================

    function test_vuln01_liquidationSeizesPriceCorrectedAmount() public {
        _postCollateral(borrower, 10e18); // 20,000 value, 16,000 borrowing power
        vm.prank(borrower);
        market.borrow(15_000e18);

        wethOracle.setPrice(1_800e18); // borrowing power falls to 14,400
        assertFalse(market.isHealthy(borrower));

        base.mint(liquidator, 1_000e18);
        vm.startPrank(liquidator);
        base.approve(address(market), 1_000e18);
        market.liquidate(borrower, 1_000e18);
        vm.stopPrank();

        // Correct: repayAmount * incentive / price = 1_000e18 * 1.10e18 / 1_800e18 ~= 0.6111 WETH.
        assertApproxEqAbs(weth.balanceOf(liquidator), 0.6111e18, 0.001e18);
        // The pre-fix formula ignored price entirely and would have seized the borrower's full
        // 10e18 collateral balance for this same repayment.
        assertLt(weth.balanceOf(liquidator), 10e18);
    }

    /// @notice Fuzz test (brief requirement): for any valid repay amount and oracle price that
    ///         leaves the borrower unhealthy, the seized collateral must exactly match the
    ///         price-converted formula (clamped to the borrower's balance) and must never exceed
    ///         what the borrower actually posted. Fails immediately against the original code,
    ///         which never divides by price at all.
    function testFuzz_vuln01_liquidateSeizeMatchesPriceFormula(uint256 repayFuzz, uint256 priceRaw) public {
        _postCollateral(borrower, 10e18);
        vm.prank(borrower);
        market.borrow(15_000e18);

        uint256 price = bound(priceRaw, 100e18, 1_800e18); // stays unhealthy vs. 16,000 power ceiling
        // Safe: `price` is bounded to [100e18, 1_800e18], far below int256's range.
        // forge-lint: disable-next-line(unsafe-typecast)
        wethOracle.setPrice(int256(price));
        assertFalse(market.isHealthy(borrower));

        uint256 owed = market.borrowBalanceOf(borrower);
        uint256 repayAmount = bound(repayFuzz, 1, owed);

        uint256 incentive = market.liquidationIncentive();
        uint256 collateralBefore = market.collateralBalance(borrower);

        uint256 seizeValueInBase = (repayAmount * incentive) / FACTOR;
        uint256 expectedSeize = (seizeValueInBase * FACTOR) / price;
        if (expectedSeize > collateralBefore) expectedSeize = collateralBefore;

        base.mint(liquidator, repayAmount);
        vm.startPrank(liquidator);
        base.approve(address(market), repayAmount);
        market.liquidate(borrower, repayAmount);
        vm.stopPrank();

        assertEq(weth.balanceOf(liquidator), expectedSeize);
        assertLe(weth.balanceOf(liquidator), collateralBefore);
    }

    // =============================================================================================
    // VULN-02 — fee-on-transfer collateral must be credited net of the fee
    // =============================================================================================

    function test_vuln02_feeOnTransferCollateralCreditsNetAmountOnly() public {
        FeeOnTransferERC20 strm = new FeeOnTransferERC20("Stream Reward", "STRM", 200); // 2% fee
        MockOracle strmOracle = new MockOracle(5e18);
        LendingMarket strmMarket =
            _deployMarket(admin, guardian, address(strmOracle), address(base), address(strm), 0.50e18, 1.15e18);

        strm.mint(borrower, 100e18);
        vm.startPrank(borrower);
        strm.approve(address(strmMarket), 100e18);
        strmMarket.supplyCollateral(100e18);
        vm.stopPrank();

        // Only 98 STRM actually arrive after the 2% fee; the market must credit exactly that, not
        // the 100 the caller passed in.
        assertEq(strmMarket.collateralBalance(borrower), 98e18);
        assertEq(strmMarket.totalCollateral(), 98e18);
        // The core solvency invariant: recorded collateral can never outstrip what's actually held.
        assertEq(strm.balanceOf(address(strmMarket)), strmMarket.totalCollateral());
    }

    // =============================================================================================
    // VULN-03 — only admin (not the pause guardian) may repoint the oracle
    // =============================================================================================

    function test_vuln03_guardianCannotSetOracle() public {
        MockOracle rogueOracle = new MockOracle(1e18);

        vm.prank(guardian);
        vm.expectRevert(LendingMarket.NotAdmin.selector);
        market.setOracle(address(rogueOracle));

        vm.prank(admin);
        market.setOracle(address(rogueOracle));
        assertEq(address(market.oracle()), address(rogueOracle));
    }

    // =============================================================================================
    // VULN-04 — oracle answers must be positive and fresh
    // =============================================================================================

    function test_vuln04_stalePriceReverts() public {
        _postCollateral(borrower, 10e18);
        vm.prank(borrower);
        market.borrow(5_000e18);

        vm.warp(block.timestamp + market.MAX_PRICE_STALENESS() + 1);

        vm.expectRevert(LendingMarket.StalePrice.selector);
        market.isHealthy(borrower);
    }

    function test_vuln04_nonPositivePriceReverts() public {
        wethOracle.setPrice(0);
        vm.expectRevert(LendingMarket.InvalidPrice.selector);
        market.getPrice();

        wethOracle.setPrice(-1);
        vm.expectRevert(LendingMarket.InvalidPrice.selector);
        market.getPrice();
    }

    // =============================================================================================
    // VULN-05 — token calls that "fail" by returning false must not be trusted
    // =============================================================================================

    function test_vuln05_falseReturningTokenTransferReverts() public {
        FalseReturningERC20 flaky = new FalseReturningERC20("Flaky", "FLK");
        MockOracle flakyOracle = new MockOracle(1e18);
        LendingMarket flakyMarket =
            _deployMarket(admin, guardian, address(flakyOracle), address(flaky), address(weth), 0.80e18, 1.10e18);

        flaky.mint(supplier, 1_000e18);
        vm.startPrank(supplier);
        flaky.approve(address(flakyMarket), 1_000e18);
        flaky.setFailSilently(true);

        vm.expectRevert(LendingMarket.TransferFailed.selector);
        flakyMarket.supply(1_000e18);
        vm.stopPrank();

        // No tokens moved, so nothing should have been credited.
        assertEq(flakyMarket.supplyBalanceOf(supplier), 0);
    }

    // =============================================================================================
    // VULN-06 — withdrawCollateral() must accrue interest before checking health
    // =============================================================================================

    function test_vuln06_withdrawCollateralAccruesInterestBeforeHealthCheck() public {
        _postCollateral(borrower, 10e18); // 16,000 borrowing power at price 2,000, CF 0.80
        vm.prank(borrower);
        market.borrow(12_000e18);

        // Let a long time pass with nobody calling accrueInterest(). Refresh the oracle's
        // timestamp (price unchanged) so this test isolates VULN-06 from VULN-04's staleness
        // check rather than tripping over it.
        vm.warp(block.timestamp + 365 days);
        wethOracle.setPrice(2_000e18);

        uint256 staleDebt = market.borrowBalanceOf(borrower); // still reflects the pre-warp index

        uint256 snapshotId = vm.snapshotState();
        market.accrueInterest();
        uint256 accruedDebt = market.borrowBalanceOf(borrower);
        vm.revertToState(snapshotId);

        // Sanity check: the scenario only tests anything if interest actually accrued.
        assertGt(accruedDebt, staleDebt);

        // Pick a withdrawal that is healthy against the stale debt but not against the correctly
        // accrued debt.
        uint256 withdrawAmount = 2.3e18;
        uint256 remainingCollateral = 10e18 - withdrawAmount;
        // Multiply fully before dividing (single division at the end) to avoid the intermediate
        // truncation the two-step order would introduce.
        uint256 borrowingPowerAfter = (remainingCollateral * 2_000e18 * 0.80e18) / (FACTOR * FACTOR);

        assertGe(borrowingPowerAfter, staleDebt);
        assertLt(borrowingPowerAfter, accruedDebt);

        vm.prank(borrower);
        vm.expectRevert(LendingMarket.Undercollateralized.selector);
        market.withdrawCollateral(withdrawAmount);
    }

    // =============================================================================================
    // VULN-07 — reentrancy guard blocks a re-entrant call mid-transfer
    // =============================================================================================

    function test_vuln07_reentrantTokenCannotDoubleAct() public {
        ReentrantERC20 evilToken = new ReentrantERC20("Evil", "EVL");
        MockOracle evilOracle = new MockOracle(1e18);
        LendingMarket evilMarket =
            _deployMarket(admin, guardian, address(evilOracle), address(base), address(evilToken), 0.80e18, 1.10e18);

        evilToken.mint(attacker, 10e18);
        vm.startPrank(attacker);
        evilToken.approve(address(evilMarket), type(uint256).max);

        // Arm the token to re-enter borrow() mid-transferFrom, while inside supplyCollateral().
        evilToken.armReentrancy(address(evilMarket), abi.encodeCall(LendingMarket.borrow, (1)));

        // The reentrant borrow() is blocked by the nonReentrant lock and reverts; that failure
        // propagates back through the token's transferFrom and the market's safe-transfer
        // wrapper, so the whole supplyCollateral() call reverts too.
        vm.expectRevert();
        evilMarket.supplyCollateral(1e18);
        vm.stopPrank();

        // The entire transaction, including the attempted reentrant borrow, must be rolled back.
        assertEq(evilMarket.collateralBalance(attacker), 0);
        assertEq(evilMarket.borrowPrincipal(attacker), 0);
    }

    // =============================================================================================
    // VULN-08 — initialize() validates the same invariants setParameters() enforces
    // =============================================================================================

    function test_vuln08_initializeRejectsZeroAddressesAndBadBounds() public {
        LendingMarket impl = new LendingMarket();

        vm.expectRevert(LendingMarket.ZeroAddress.selector);
        impl.initialize(
            address(0), guardian, address(wethOracle), address(base), address(weth), 0.80e18, 1.10e18, RATE_PER_SECOND
        );

        vm.expectRevert(LendingMarket.CollateralFactorTooHigh.selector);
        impl.initialize(
            admin, guardian, address(wethOracle), address(base), address(weth), 1.01e18, 1.10e18, RATE_PER_SECOND
        );

        vm.expectRevert(LendingMarket.LiquidationIncentiveTooLow.selector);
        impl.initialize(
            admin, guardian, address(wethOracle), address(base), address(weth), 0.80e18, 0.99e18, RATE_PER_SECOND
        );
    }

    // =============================================================================================
    // VULN-09 — setParameters() enforces upper bounds on incentive and borrow rate
    // =============================================================================================

    function test_vuln09_setParametersRejectsExcessiveIncentiveAndRate() public {
        // Read the caps up front: vm.expectRevert() only intercepts the very next external call,
        // and market.MAX_...() is itself an external view call that would otherwise be caught
        // instead of setParameters().
        uint256 tooHighIncentive = market.MAX_LIQUIDATION_INCENTIVE() + 1;
        uint256 tooHighRate = market.MAX_BORROW_RATE_PER_SECOND() + 1;

        vm.startPrank(admin);

        vm.expectRevert(LendingMarket.LiquidationIncentiveTooHigh.selector);
        market.setParameters(0.80e18, tooHighIncentive, RATE_PER_SECOND);

        vm.expectRevert(LendingMarket.BorrowRateTooHigh.selector);
        market.setParameters(0.80e18, 1.10e18, tooHighRate);

        vm.stopPrank();
    }

    // =============================================================================================
    // VULN-10 — borrow index must not accrue while borrows are zero
    // =============================================================================================

    function test_vuln10_borrowIndexDoesNotDriftWithZeroBorrows() public {
        // No one has borrowed anything yet. Let a long time pass and accrue.
        uint256 indexBefore = market.baseBorrowIndex();
        vm.warp(block.timestamp + 365 days);
        wethOracle.setPrice(2_000e18); // refresh the oracle's timestamp; price is unchanged
        market.accrueInterest();

        // With the fix, an idle index with zero borrows never grows. Pre-fix, this would have
        // compounded for a full year at RATE_PER_SECOND.
        assertEq(market.baseBorrowIndex(), indexBefore);

        // A borrow taken out right after should record the exact principal implied by an
        // unchanged index, not a principal rounded down by an inflated one.
        _postCollateral(borrower, 10e18);
        vm.prank(borrower);
        market.borrow(1_000e18);

        uint256 expectedPrincipal = (1_000e18 * FACTOR) / indexBefore;
        assertEq(market.borrowPrincipal(borrower), expectedPrincipal);
        assertGt(market.borrowPrincipal(borrower), 0);
    }

    // =============================================================================================
    // VULN-11 — borrow()/withdraw() enforce on-chain liquidity
    // =============================================================================================

    function test_vuln11_withdrawRevertsWhenLiquidityExhausted() public {
        // Borrow out effectively all of the pool's idle base asset.
        _postCollateral(borrower, 10_000e18); // way over-collateralized so the borrow itself succeeds
        vm.prank(borrower);
        market.borrow(999_999e18);

        uint256 idle = base.balanceOf(address(market));
        assertLt(idle, 1_000_000e18);

        vm.prank(supplier);
        vm.expectRevert(LendingMarket.InsufficientLiquidity.selector);
        market.withdraw(idle + 1);

        // Withdrawing exactly the idle amount still works.
        vm.prank(supplier);
        market.withdraw(idle);
    }

    function test_vuln11_borrowRevertsWhenLiquidityExhausted() public {
        _postCollateral(borrower, 1_000_000e18); // more than enough collateral/health headroom
        uint256 idle = base.balanceOf(address(market));

        vm.prank(borrower);
        vm.expectRevert(LendingMarket.InsufficientLiquidity.selector);
        market.borrow(idle + 1);
    }
}
