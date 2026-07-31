# Gas Optimization Suggestions — `LendingMarket`

**Status: GAS-01 has been implemented** (see `src/LendingMarket.sol`'s `nonReentrant` modifier and
the README's "Gas optimizations" section). The rest of this document remains a findings record for
the other candidates. Each item shows the code as it looked before GAS-01 ("Before"), the
optimization ("After"), and a **measured** gas delta.

**How the numbers below were measured:** each optimization was applied to a scratch copy of the
function in isolation, exercised against the existing test suite with `forge test --gas-report
--fuzz-seed 0x1` (a fixed seed so the fuzz/invariant call sequences are byte-identical between the
"before" and "after" runs — the only variable is the code change itself), and then reverted before
moving to the next item. `src/LendingMarket.sol` has been confirmed to match its original state
(`forge build`/`forge test` both clean, all 28 tests passing) — nothing here is speculative EVM
opcode-costing, it's actual before/after numbers from this codebase's own test suite. One finding
(GAS-03) turned out to have **no** measurable benefit despite looking correct on paper, which is
exactly why this section exists instead of just shipping the diffs.

| ID | Optimization | Location | Measured Δ | Worth it? |
|---|---|---|---|---|
| GAS-01 | Reentrancy lock uses `0`/`1`; every guarded call pays the expensive cold zero→nonzero `SSTORE` | `nonReentrant` modifier | **−17,099 to −17,100 gas per call**, on every guarded function (13–59% of that function's own cost, see table below) | **Yes — ✅ implemented** |
| GAS-05 | `isHealthy()`/`borrowBalanceOf()` recompute the same borrower's debt twice; `collateralBalance` read three times | `liquidate()` | **−1,273 gas per successful liquidation** (measured directly) | **Yes** — real, meaningful win; moderate refactor (splits `isHealthy`) |
| GAS-04 | `borrowPrincipal[msg.sender]` and `baseBorrowIndex` each read twice | `repay()` | **−522 gas per call** (~1.05%) | **Marginal yes** — real but small; only worth it bundled with other changes, not as its own review cycle |
| GAS-02 | `baseBorrowIndex`/`baseSupplyIndex` each read from storage twice | `accrueInterest()` | **−280 to −504 gas per call**, only when interest is actually accruing (~1–2%) | **Marginal yes** — same caveat as GAS-04, smaller still |
| GAS-03 | Mapping slot read twice (check, then subtract) + checked-arithmetic overhead | `withdraw()`, `withdrawCollateral()` | **~0 gas measured** (flat to +3 gas, i.e. no benefit or a trace regression) | **No** — looked correct on paper, doesn't pay off in practice; see explanation below |

---

## GAS-01 — Reentrancy lock: use a `1`/`2` sentinel instead of `0`/`1` — ✅ implemented

**Location:** `_reentrancyLock` storage variable and the `nonReentrant` modifier.

**Explanation:** Under the previous scheme, the modifier's lock step wrote `1` into a slot whose
resting value was `0` (`unlock()` always reset it back to `0` at the end of every call). An `SSTORE`
that transitions a slot from zero to nonzero is the most expensive kind (allocating a fresh,
non-empty slot), whereas a transition between two nonzero values costs a small fraction of that.
Because this contract always unlocks back to `0`, **every single guarded call pays the expensive
zero→nonzero cost again** — the classic optimization (used by OpenZeppelin's `ReentrancyGuard`
since v4) is to never let the slot rest at zero: use `1` to mean "unlocked" and `2` to mean
"locked". The check must still tolerate the slot's current zero-default for already-listed markets
(this contract's `_reentrancyLock` was appended with "no migration step" as an explicit design
goal for VULN-07) — treating `0` as equivalent to "unlocked" does that for free, and the slot
self-heals to the `1`/`2` scheme after its first use and never returns to zero after that.

**Measured savings** (median gas, fixed fuzz seed, same test suite before/after):

| Function | Before | After | Δ | % of that call |
|---|---|---|---|---|
| `withdrawCollateral` | 29,056 | 11,956 | −17,100 | −58.9% |
| `withdraw` | 31,318 | 14,218 | −17,100 | −54.6% |
| `liquidate` | 31,535 | 14,435 | −17,100 | −54.2%¹ |
| `repay` | 49,756 | 32,657 | −17,099 | −34.4% |
| `withdrawReserves` | 53,628 | 36,528 | −17,100 | −31.9% |
| `supply` | 82,372 | 65,273 | −17,099 | −20.8% |
| `borrow` | 128,233 | 111,134 | −17,099 | −13.3% |
| `supplyCollateral` | 111,028 | 93,929 | −17,099 | −15.4% |

¹ `liquidate`'s median call in this suite is dominated by the `BorrowerIsHealthy` early-revert path
rather than a full seize-and-transfer. That the saving still shows up there is itself informative:
because a `revert` only returns *unused* gas, the lock's `SSTORE` is paid for the moment execution
enters the function body, whether or not the call ultimately succeeds. This optimization pays off
on every call to a guarded function, not just the successful ones.

This was, without qualification, the highest-value change in this document: a double-digit
percentage reduction on every state-changing function in the contract, from a two-line change with
no external behavior difference and no storage-layout risk. This is now live in
`src/LendingMarket.sol` (and noted in the README's "Gas optimizations" section).

Before (as it looked prior to this change):

```solidity
    // --- reentrancy guard (VULN-07) ---
    // Appended at the end of the existing layout so the live proxy's storage stays compatible.
    // Left at its zero default (unlocked) so already-initialized markets need no migration step.
    uint256 private _reentrancyLock;
    ...
    /// @notice Blocks reentrant calls into any guarded function. See VULN-07.
    modifier nonReentrant() {
        if (_reentrancyLock == 1) revert ReentrantCall();
        _reentrancyLock = 1;
        _;
        _reentrancyLock = 0;
    }
```

After (current code):

```65:66:src/LendingMarket.sol
    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED = 2;
```

```105:162:src/LendingMarket.sol
    // --- reentrancy guard (VULN-07) ---
    // Appended at the end of the existing layout so the live proxy's storage stays compatible.
    // Zero-initialized on already-initialized markets; the modifier below treats 0 the same as
    // _NOT_ENTERED, so it self-heals to the 1/2 sentinel scheme on first use with no migration
    // step, and (unlike a 0/1 scheme) never returns to the zero default again after that — every
    // lock/unlock after the first call is a cheap nonzero-to-nonzero SSTORE instead of repeatedly
    // paying for a fresh zero-to-nonzero write. See GAS-01 in findings/gas-optimization-suggestions.md.
    uint256 private _reentrancyLock;
    ...
    /// @notice Blocks reentrant calls into any guarded function. See VULN-07.
    modifier nonReentrant() {
        if (_reentrancyLock == _ENTERED) revert ReentrantCall();
        _reentrancyLock = _ENTERED;
        _;
        _reentrancyLock = _NOT_ENTERED;
    }
```

---

## GAS-05 — `liquidate()`: don't recompute the borrower's debt twice, cache collateral, skip redundant overflow checks

**Location:** `liquidate()` and `isHealthy()`.

**Explanation:** `isHealthy(borrower)` internally calls `borrowBalanceOf(borrower)` to get the
borrower's debt, uses it, and returns a `bool` — throwing that debt value away. Three lines later,
`liquidate()` calls `borrowBalanceOf(borrower)` again to get `owed`, recomputing the exact same
`borrowPrincipal[borrower]` read, `baseBorrowIndex` read, and multiply/divide from scratch.
Splitting `isHealthy()` into a thin public wrapper plus an internal `_isHealthy(account, debt)`
that accepts an already-known debt value lets `liquidate()` compute the debt once and reuse it for
both the health check and the `owed` clamp, without changing `isHealthy()`'s external signature or
behavior. Separately, `collateralBalance[borrower]` is read once to clamp `seizeAmount` and again
for the `-=` — cached the same way. The two subtractions are provably safe following the same
floor-division and clamp-before-use reasoning as GAS-04, so they move into an `unchecked` block.

**Measured savings:** isolating this change and comparing the two deterministic tests that exercise
a full, successful liquidation end-to-end:

| Test | Before | After | Δ |
|---|---|---|---|
| `test_underwaterPositionCanBeLiquidated` | 640,543 | 639,270 | −1,273 |
| `test_vuln01_liquidationSeizesPriceCorrectedAmount` | 634,061 | 632,788 | −1,273 |

Both tests agree exactly on the delta, which is a good sign it's a real, deterministic effect and
not noise. (The aggregate fuzz/invariant "liquidate" row in the gas report barely moves, because —
per the GAS-01 footnote above — most of that sample is the cheap early-revert path, which never
reaches this code; measuring against the two tests that actually complete a liquidation is the
correct way to see this optimization's effect.) As a minor offsetting cost, calling `isHealthy()`
directly (its own row in the gas report) went up by about 28 gas (17,094→17,106 min, 21,769→21,797
median) from the extra internal call indirection — negligible next to the 1,273 gas saved on the
path that matters.

**Verdict: worth it.** ~1,273 gas is a genuine, non-trivial saving on a function that already does
real work (price lookup, two transfers), and removing a duplicate debt computation is arguably a
readability improvement too — it makes explicit that `liquidate()` computes the borrower's debt
once and threads it through, rather than leaving it implicit that two calls happen to agree.

Before:

```349:420:src/LendingMarket.sol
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
```

After:

```solidity
    function liquidate(address borrower, uint256 repayAmount) external whenNotPaused nonReentrant {
        if (repayAmount == 0) revert ZeroAmount();
        accrueInterest();

        uint256 accountPrincipal = borrowPrincipal[borrower];
        uint256 borrowIndex = baseBorrowIndex;
        uint256 owed = (accountPrincipal * borrowIndex) / FACTOR;
        if (_isHealthy(borrower, owed)) revert BorrowerIsHealthy();

        if (repayAmount > owed) repayAmount = owed;

        // VULN-01: the incentivized repay value is denominated in base-asset terms; it must be
        // converted through the oracle price to collateral units before being paid out. Without
        // this, `seizeAmount` was off by orders of magnitude for any market priced away from 1:1.
        uint256 price = getPrice();
        uint256 seizeValueInBase = (repayAmount * liquidationIncentive) / FACTOR;
        uint256 seizeAmount = (seizeValueInBase * FACTOR) / price;

        uint256 accountCollateral = collateralBalance[borrower];
        if (seizeAmount > accountCollateral) {
            seizeAmount = accountCollateral;
        }

        uint256 principal = (repayAmount * FACTOR) / borrowIndex;

        // Safe: principal <= accountPrincipal (repayAmount <= owed, floor round-trip through the
        // same index); seizeAmount <= accountCollateral (just clamped above); the pool-wide
        // totals are sums over every account, so they're always >= any single account's balance.
        unchecked {
            borrowPrincipal[borrower] = accountPrincipal - principal;
            totalBorrowPrincipal -= principal;

            collateralBalance[borrower] = accountCollateral - seizeAmount;
            totalCollateral -= seizeAmount;
        }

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
        return _isHealthy(account, borrowBalanceOf(account));
    }

    /// @dev Shared by isHealthy() and liquidate(), which already has `debt` on hand and would
    ///      otherwise recompute it (a mapping read, an index read, and a multiply/divide).
    function _isHealthy(address account, uint256 debt) internal view returns (bool) {
        if (debt == 0) return true;

        uint256 collateralValue = (collateralBalance[account] * getPrice()) / FACTOR;
        uint256 borrowingPower = (collateralValue * collateralFactor) / FACTOR;

        return borrowingPower >= debt;
    }
```

---

## GAS-04 — `repay()`: cache principal/index, skip redundant overflow checks

**Location:** `repay()`.

**Explanation:** `borrowBalanceOf(msg.sender)` reads `borrowPrincipal[msg.sender]` and
`baseBorrowIndex`; `_principalForBorrow(amount)` a few lines later reads `baseBorrowIndex` again;
and `borrowPrincipal[msg.sender] -= principal` reads the same mapping slot a second time. Unlike
GAS-03 below, the duplicated reads here cross two separate internal function calls
(`borrowBalanceOf` and `_principalForBorrow`), not one expression, so the compiler doesn't already
collapse them — caching genuinely removes work. The subtraction is provably safe: `amount <= owed`
by construction, and converting a present value back to principal through the same index via floor
division can only ever produce `principal <= accountPrincipal`, so `accountPrincipal - principal`
cannot underflow and can be wrapped in `unchecked`.

**Measured savings:** isolated `repay()` median gas (fixed seed): **49,756 → 49,234, a real −522
gas (−1.05%)**.

**Verdict: marginal yes.** It's a genuine, reproducible saving, not noise — but at ~1% of the
function's cost, it's not worth spinning up its own review/audit cycle for. Bundle it with GAS-01
(which touches the same function anyway via the `nonReentrant` modifier) rather than shipping it
alone.

Before:

```321:337:src/LendingMarket.sol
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
```

After:

```solidity
    function repay(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        accrueInterest();

        uint256 accountPrincipal = borrowPrincipal[msg.sender];
        uint256 borrowIndex = baseBorrowIndex;
        uint256 owed = (accountPrincipal * borrowIndex) / FACTOR;
        if (amount > owed) amount = owed;

        uint256 principal = (amount * FACTOR) / borrowIndex;

        // VULN-07: effects before the external interaction.
        // Safe: amount <= owed, and converting back to principal through the same index via
        // floor division can only yield principal <= accountPrincipal; totalBorrowPrincipal is
        // the sum of every borrower's principal, so it's always >= accountPrincipal >= principal.
        unchecked {
            borrowPrincipal[msg.sender] = accountPrincipal - principal;
            totalBorrowPrincipal -= principal;
        }

        _safeTransferFrom(baseToken, msg.sender, address(this), amount);

        emit Repay(msg.sender, amount);
    }
```

---

## GAS-02 — `accrueInterest()`: cache the two indices instead of re-reading them

**Location:** `accrueInterest()`.

**Explanation:** `baseBorrowIndex` is read once inside `presentValueBorrow(totalBorrowPrincipal)`
and again in `baseBorrowIndex += (baseBorrowIndex * interest) / FACTOR`. `baseSupplyIndex` follows
the identical pattern via `presentValueSupply(totalSupplyPrincipal)`. Reading each index once into a
local and reusing it removes the duplicate reads without changing any arithmetic. This only matters
when `elapsed > 0` — the early `if (elapsed == 0) return;` guard means back-to-back calls within the
same block never reach the duplicated reads at all, so the saving doesn't apply to every call to
every guarded function, only to the (still frequent) ones where real time has actually passed since
the last accrual.

**Measured savings:** isolated `accrueInterest()` gas on calls where interest actually accrues:
median **25,136 → 24,632 (−504 gas, ≈2.0%)**, min **24,497 → 24,217 (−280 gas, ≈1.1%)**.

**Verdict: marginal yes**, same reasoning as GAS-04 — real but small, and `accrueInterest()` is
called from nearly every other function, so on its own it's a fine drive-by improvement to bundle
with GAS-01, but not a compelling reason for a standalone change.

Before:

```211:233:src/LendingMarket.sol
    function accrueInterest() public {
        uint256 elapsed = block.timestamp - lastAccrualTime;
        if (elapsed == 0) return;

        uint256 interest = borrowRatePerSecond * elapsed;

        uint256 borrowsBefore = presentValueBorrow(totalBorrowPrincipal);
        uint256 suppliesBefore = presentValueSupply(totalSupplyPrincipal);

        baseBorrowIndex += (baseBorrowIndex * interest) / FACTOR;

        uint256 totalInterestAccrued = (borrowsBefore * interest) / FACTOR;
        uint256 reserveShare = (totalInterestAccrued * reserveFactor) / FACTOR;

        if (suppliesBefore > 0) {
            uint256 supplierShare = totalInterestAccrued - reserveShare;
            baseSupplyIndex += (baseSupplyIndex * supplierShare) / suppliesBefore;
        }

        reserves += reserveShare;

        lastAccrualTime = block.timestamp;
    }
```

After:

```solidity
    function accrueInterest() public {
        uint256 elapsed = block.timestamp - lastAccrualTime;
        if (elapsed == 0) return;

        uint256 interest = borrowRatePerSecond * elapsed;

        uint256 borrowIndex = baseBorrowIndex;
        uint256 supplyIndex = baseSupplyIndex;

        uint256 borrowsBefore = (totalBorrowPrincipal * borrowIndex) / FACTOR;
        uint256 suppliesBefore = (totalSupplyPrincipal * supplyIndex) / FACTOR;

        baseBorrowIndex = borrowIndex + (borrowIndex * interest) / FACTOR;

        uint256 totalInterestAccrued = (borrowsBefore * interest) / FACTOR;
        uint256 reserveShare = (totalInterestAccrued * reserveFactor) / FACTOR;

        if (suppliesBefore > 0) {
            uint256 supplierShare = totalInterestAccrued - reserveShare;
            baseSupplyIndex = supplyIndex + (supplyIndex * supplierShare) / suppliesBefore;
        }

        reserves += reserveShare;

        lastAccrualTime = block.timestamp;
    }
```

---

## GAS-03 — `withdraw()` / `withdrawCollateral()`: measured, and not worth doing

**Location:** `withdraw()` and `withdrawCollateral()`.

**The theory:** both functions read the caller's mapping slot once to validate the amount (`if
(supplyPrincipal[msg.sender] < principal) ...` / `if (collateralBalance[msg.sender] < amount)
...`), then read it again as part of the `-=` a few lines later — the same "cache a repeated
mapping read" pattern as GAS-04/GAS-05, plus the same "skip the overflow check we just proved
unnecessary" pattern via `unchecked`.

**What actually happened when measured:** applying *both* the cache and `unchecked` together moved
`withdraw`'s median from 31,318 to 31,321 (**+3 gas** — a trace regression) and `withdrawCollateral`
from 29,056 to 29,059 (**+3 gas**). Isolating `unchecked` alone (no caching) produced **exactly the
same gas** as the original code, down to the integer, for both functions. Two independent, working
hypotheses for why:

1. The two reads (`supplyPrincipal[msg.sender]` in the `if` and again in the `-=`, or the
   `collateralBalance[msg.sender]` equivalent) sit inside one straight-line basic block with no
   intervening writes to that slot — exactly the shape the Solidity legacy optimizer's local
   common-subexpression elimination already collapses. Manually caching it doesn't remove a real
   `SLOAD` that the compiler was still emitting; it just adds a local variable the optimizer has to
   shuffle, which is consistent with the small *regression* seen in the combined variant.
2. Solidity's checked-subtraction overflow guard is a handful of gas (`LT`/`JUMPI`), and skipping it
   via `unchecked` doesn't move the needle enough to register against a call this size.

This is the difference between GAS-03 and GAS-04/GAS-05: in `repay()` and `liquidate()`, the
duplicated read is separated by a call to a *different internal function*
(`borrowBalanceOf`/`_principalForBorrow`, or `isHealthy`/`borrowBalanceOf`), which the legacy
optimizer does **not** see through — so caching there removes a real, measured `SLOAD`. In
`withdraw()`/`withdrawCollateral()`, the two reads are close enough together, with nothing else in
between, that the compiler was already handling it.

**Verdict: not worth it.** Zero measured benefit (and a hint of regression) for two functions that
would otherwise be prime, obvious-looking candidates — this is the textbook case for why gas
"optimizations" should be measured, not just pattern-matched from a checklist. The before/after
code is included below for completeness, but shouldn't be applied.

Before (`withdraw`):

```253:266:src/LendingMarket.sol
    function withdraw(uint256 amount) external whenNotPaused nonReentrant {
        if (amount == 0) revert ZeroAmount();
        accrueInterest();

        uint256 principal = _principalForSupply(amount);
        if (supplyPrincipal[msg.sender] < principal) revert InsufficientBalance();

        supplyPrincipal[msg.sender] -= principal;
        totalSupplyPrincipal -= principal;

        _safeTransfer(baseToken, msg.sender, amount);

        emit Withdraw(msg.sender, amount);
    }
```

"After" (measured to be worthless — not recommended):

```solidity
    function withdraw(uint256 amount) external whenNotPaused nonReentrant {
        if (amount == 0) revert ZeroAmount();
        accrueInterest();

        uint256 principal = _principalForSupply(amount);
        uint256 accountPrincipal = supplyPrincipal[msg.sender];
        if (accountPrincipal < principal) revert InsufficientBalance();

        unchecked {
            supplyPrincipal[msg.sender] = accountPrincipal - principal;
            totalSupplyPrincipal -= principal;
        }

        _safeTransfer(baseToken, msg.sender, amount);

        emit Withdraw(msg.sender, amount);
    }
```

(`withdrawCollateral()` follows the identical pattern and measured the identical result — not
reproduced here for brevity.)

---

## Considered and not recommended

- **Reordering or repacking existing storage variables** (e.g. moving the two `bool`s next to
  other small types, or interleaving `reserveFactor`/`reserves` with existing fields to save
  slots). `paused` and `_initialized` are already packed into a single slot by the compiler as-is
  (confirmed via `forge inspect LendingMarket storage-layout`), so there's nothing to gain there.
  More importantly, this contract is live behind a `TransparentUpgradeableProxy` — every prior fix
  in this codebase (the reentrancy lock, `reserveFactor`, `reserves`) was deliberately *appended* to
  the end of the layout to avoid corrupting already-initialized proxy storage. Reordering anything
  above that append point would silently shift every subsequent slot and must not be done to a
  contract with live deployments.
- **Changing `public`/`external` visibility.** Every currently-`public` function
  (`accrueInterest`, `presentValueBorrow`/`Supply`, `isHealthy`, `getPrice`, `borrowBalanceOf`,
  `supplyBalanceOf`) is called internally from at least one other function, so it can't be narrowed
  to `external` without an extra self-call. Every state-changing function that could be `external`
  already is.
- **`immutable` for `baseToken`/`collateralToken`/`oracle`.** These look like natural `immutable`
  candidates, but this is an implementation contract deployed once and used behind many proxies via
  `delegatecall`; `immutable`s are baked into the implementation's own bytecode at its constructor
  time, not into each proxy's storage, so they'd be wrong (unset) for every market. The existing
  `initialize()`-based storage assignment is the correct pattern here, not an oversight.

## Bottom line

If only one of these is worth shipping on its own, it's **GAS-01** — a two-line, zero-risk change
worth 13–59% off the gas cost of every state-changing function in the contract. GAS-05 is a solid
second (~1,273 gas on every liquidation, and arguably clearer code besides). GAS-02 and GAS-04 are
real but small (~1–2%); reasonable to bundle in the same PR as GAS-01/GAS-05 since they touch
adjacent code, but neither justifies its own review cycle. GAS-03 is the useful negative result:
it looked identical in shape to GAS-04/GAS-05 but measured to be worthless, which is the whole
reason to benchmark these rather than trust the pattern.
