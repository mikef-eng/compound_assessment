// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";

import {LendingMarket} from "../src/LendingMarket.sol";
import {TransparentUpgradeableProxy} from "../src/TransparentUpgradeableProxy.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {FeeOnTransferERC20} from "../src/mocks/FeeOnTransferERC20.sol";
import {MockOracle} from "../src/mocks/MockOracle.sol";

/**
 * @notice Drives a market listed against a fee-on-transfer collateral token (mirroring the live
 *         STRM listing in script/Deploy.s.sol) through randomized supplier/borrower/liquidator
 *         actions. Every call is wrapped in try/catch and inputs are bounded so the invariant
 *         runner explores long, realistic call sequences instead of reverting immediately.
 */
contract MarketHandler is Test {
    uint256 internal constant FACTOR = 1e18;

    LendingMarket public market;
    MockERC20 public base;
    FeeOnTransferERC20 public strm;
    MockOracle public oracle;
    address public admin;

    address[] internal _actors;

    constructor(LendingMarket market_, MockERC20 base_, FeeOnTransferERC20 strm_, MockOracle oracle_, address admin_) {
        market = market_;
        base = base_;
        strm = strm_;
        oracle = oracle_;
        admin = admin_;

        for (uint256 i = 0; i < 4; i++) {
            _actors.push(address(uint160(uint256(keccak256(abi.encode("invariant-actor", i))))));
        }
    }

    function _actor(uint256 seed) internal view returns (address) {
        return _actors[seed % _actors.length];
    }

    function supply(uint256 seed, uint256 amount) external {
        address who = _actor(seed);
        amount = bound(amount, 1, 100_000e18);

        base.mint(who, amount);
        vm.startPrank(who);
        base.approve(address(market), amount);
        try market.supply(amount) {} catch {}
        vm.stopPrank();
    }

    function withdraw(uint256 seed, uint256 amount) external {
        address who = _actor(seed);
        amount = bound(amount, 1, 100_000e18);

        vm.startPrank(who);
        try market.withdraw(amount) {} catch {}
        vm.stopPrank();
    }

    function supplyCollateral(uint256 seed, uint256 amount) external {
        address who = _actor(seed);
        amount = bound(amount, 1, 1_000e18);

        strm.mint(who, amount);
        vm.startPrank(who);
        strm.approve(address(market), amount);
        try market.supplyCollateral(amount) {} catch {}
        vm.stopPrank();
    }

    function withdrawCollateral(uint256 seed, uint256 amount) external {
        address who = _actor(seed);
        amount = bound(amount, 1, 1_000e18);

        vm.startPrank(who);
        try market.withdrawCollateral(amount) {} catch {}
        vm.stopPrank();
    }

    function borrow(uint256 seed, uint256 amount) external {
        address who = _actor(seed);
        amount = bound(amount, 1, 10_000e18);

        vm.startPrank(who);
        try market.borrow(amount) {} catch {}
        vm.stopPrank();
    }

    function repay(uint256 seed, uint256 amount) external {
        address who = _actor(seed);
        amount = bound(amount, 1, 10_000e18);

        base.mint(who, amount);
        vm.startPrank(who);
        base.approve(address(market), amount);
        try market.repay(amount) {} catch {}
        vm.stopPrank();
    }

    function liquidate(uint256 seed, uint256 borrowerSeed, uint256 repayAmount) external {
        address who = _actor(seed);
        address borrowerActor = _actor(borrowerSeed);
        repayAmount = bound(repayAmount, 1, 10_000e18);

        base.mint(who, repayAmount);
        vm.startPrank(who);
        base.approve(address(market), repayAmount);
        try market.liquidate(borrowerActor, repayAmount) {} catch {}
        vm.stopPrank();
    }

    function warpAndAccrue(uint256 seed) external {
        vm.warp(block.timestamp + bound(seed, 1, 30 days));
        market.accrueInterest();
    }

    /// @notice Exercises nonzero reserve factors so the invariant run actually covers the split.
    function setReserveFactor(uint256 seed) external {
        uint256 reserveFactor_ = bound(seed, 0, FACTOR);
        vm.prank(admin);
        try market.setReserveFactor(reserveFactor_) {} catch {}
    }
}

/**
 * @notice Invariant test targeting VULN-02: recorded collateral must never exceed what the
 *         market actually holds. Against the pre-fix `supplyCollateral()`, which credits the
 *         caller's gross amount even though a fee-on-transfer token delivers less, this breaks
 *         as soon as the handler supplies STRM-like collateral.
 */
contract LendingMarketInvariantTest is Test {
    address internal admin = makeAddr("invariant-admin");
    address internal guardian = makeAddr("invariant-guardian");

    MockERC20 internal base;
    FeeOnTransferERC20 internal strm;
    MockOracle internal oracle;
    LendingMarket internal market;
    MarketHandler internal handler;

    function setUp() public {
        base = new MockERC20("Base USD", "bUSD", 18);
        strm = new FeeOnTransferERC20("Stream Reward", "STRM", 200); // 2% fee, mirrors Deploy.s.sol
        oracle = new MockOracle(5e18);

        LendingMarket impl = new LendingMarket();
        bytes memory initData = abi.encodeCall(
            LendingMarket.initialize,
            (admin, guardian, address(oracle), address(base), address(strm), 0.50e18, 1.15e18, uint256(0.05e18) / 365 days)
        );
        market = LendingMarket(address(new TransparentUpgradeableProxy(address(impl), admin, initData)));

        handler = new MarketHandler(market, base, strm, oracle, admin);

        targetContract(address(handler));
    }

    /// @notice The market can never owe out more collateral than it actually holds.
    function invariant_collateralNeverExceedsHeldBalance() public view {
        assertGe(strm.balanceOf(address(market)), market.totalCollateral());
    }

    /// @notice The market can never have lent out (in present-value terms) more base asset than
    ///         suppliers plus the protocol reserve have a claim on; borrowing is always bounded by
    ///         what was actually transferred in, regardless of how the two indices have drifted
    ///         from accrual. Reserves must be included once a nonzero reserve factor is active:
    ///         interest diverted to reserves grows borrower debt without growing supplier claims
    ///         by the same amount, so the pre-reserve-factor invariant
    ///         (`presentValueSupply >= presentValueBorrow`) is no longer sufficient on its own.
    function invariant_borrowsNeverExceedSuppliesPlusReserves() public view {
        assertGe(
            market.presentValueSupply(market.totalSupplyPrincipal()) + market.reserves(),
            market.presentValueBorrow(market.totalBorrowPrincipal())
        );
    }
}
