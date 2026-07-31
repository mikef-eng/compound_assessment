# LendingMarket

Single-collateral money market. Suppliers deposit the base asset and earn interest, borrowers post
collateral and draw the base asset against it, and positions that fall below their borrowing power
can be liquidated.

## Running it

The project is self-contained. `forge-std` is vendored under `lib/`, so no network access or
`forge install` is needed.

```bash
forge build
forge test
forge test -vvv --match-test <name>     # a single test, with traces
```

Requires Foundry. If you do not have it: `curl -L https://foundry.paradigm.xyz | bash && foundryup`

## Layout

```
src/
  LendingMarket.sol                 the fixed implementation (ship target)
  LendingMarketOriginal.sol         pre-fix snapshot used only for the upgrade test/script
  TransparentUpgradeableProxy.sol   the proxy the market is deployed behind
  interfaces/                       IERC20, IPriceOracle (Chainlink-style aggregator)
  mocks/                            test doubles: base/collateral tokens, oracle, and tokens with
                                     adversarial behavior (fee-on-transfer, false-returning,
                                     reentrant) used to regression-test the findings below
script/
  Deploy.s.sol                      staging deployment, mirrors the production topology
  Upgrade.s.sol                     points an existing proxy at a new LendingMarket implementation
findings/
  sonnet-5-vulnerability-scan.md    first-pass review (Claude Sonnet 5) → VULN-01..09
  composer-2.5-vulnerability-scan.md second-pass review (Composer 2.5) → VULN-10..11 + deferred
  gas-optimization-suggestions.md   measured gas candidates (GAS-01 shipped)
test/
  LendingMarket.t.sol               the original happy-path suite
  LendingMarketSecurity.t.sol       regression tests for VULN-01..11 (findings below)
  LendingMarketReserves.t.sol       unit + fuzz tests for the reserve factor (below)
  LendingMarketInvariant.t.sol      invariant test: recorded collateral vs. actual token balance,
                                     and borrows vs. supplies + reserves
  LendingMarketUpgrade.t.sol        seeds state on LendingMarketOriginal behind a proxy, upgrades
                                     to LendingMarket, asserts balances/indices survive
```

## How it works

**Accounting.** Supplier and borrower balances are stored as *principal* and scaled by two global
indices, `baseSupplyIndex` and `baseBorrowIndex`. `accrueInterest()` advances both to the current
timestamp. Present value is `principal * index / 1e18`.

**Scaling.** Everything is 1e18 fixed point unless stated otherwise. The oracle quotes collateral
in base-asset terms, also 1e18.

**Borrowing power.** `collateralBalance * price * collateralFactor`, all 1e18 scaled. A position is
healthy while its borrowing power covers its debt. `isHealthy()` is the single source of truth for
this and is checked on any path that increases risk.

**Liquidation.** Once a position is unhealthy, anyone may repay part of its debt and receive
collateral in exchange, plus the liquidation incentive.

**Deployment.** Each market is an implementation behind its own `TransparentUpgradeableProxy`. All
market state lives in the proxy's storage. The admin address owns upgrades and risk parameters. A
separate pause guardian exists so the market can be stopped quickly without reaching for the admin
key.

**Reserves.** `reserveFactor` (1e18 scaled, default `0`) is the share of accrued borrower interest
diverted to a protocol-owned reserve instead of suppliers. Borrowers always pay the full accrued
interest — `baseBorrowIndex` growth is completely unaffected by the reserve factor; it only changes
how that interest is *split* between `baseSupplyIndex` and `reserves`:

```
totalInterestAccrued = borrowsBefore * interest / 1e18
reserveShare          = totalInterestAccrued * reserveFactor / 1e18   // truncates down
supplierShare         = totalInterestAccrued - reserveShare           // absorbs the remainder
```

Because `supplierShare` is defined as the remainder rather than computed independently,
`reserveShare + supplierShare == totalInterestAccrued` holds exactly on every accrual — no value is
created or destroyed, and any rounding dust favors suppliers, never the protocol. With
`reserveFactor` at its zero default, `reserveShare` is always `0`, so already-listed markets are
byte-for-byte unaffected until governance opts in via `setReserveFactor()` (`onlyAdmin`, capped at
100%).

`reserves` is an **accrued claim in present-value base-asset terms, not a segregated cash
balance** — exactly analogous to how a supplier's present value is a claim on the shared pool
rather than a literal set-aside balance. No tokens move when `reserves` grows; the increase is only
realized later, out of the same pool of base-asset liquidity suppliers and borrowers already share,
when `withdrawReserves()` (`onlyAdmin`) is called. One consequence of `reserves` being a claim
rather than ring-fenced cash: at high utilization, `reserves` can exceed the market's actual
`baseToken` balance at a given moment, because most of the liquidity is out on loan. To make that
failure mode legible, `withdrawReserves()` checks the claim ceiling and the liquidity ceiling
separately, reverting with a distinct error for each:

- `InsufficientReserves()` — the request exceeds what has accrued (a bad request; asking for more
  than the protocol is owed).
- `InsufficientLiquidity()` — the request is within the accrued claim, but exceeds the base asset
  currently sitting in the contract (a timing issue; wait for repayments before retrying).

## Roles

| Role | Held by | Remit |
|---|---|---|
| `admin` | governance timelock | upgrades, risk parameters, wiring, `setReserveFactor`, `withdrawReserves` |
| `pauseGuardian` | operations multisig | stopping the market in an incident |

## Listed markets

See `script/Deploy.s.sol` for the current staging configuration and the collateral assets listed
against the base asset.

## Findings

The table below is ordered by severity (Critical → High → Medium → Low). IDs reflect discovery
order, not severity rank: VULN-01..09 are from
[findings/sonnet-5-vulnerability-scan.md](findings/sonnet-5-vulnerability-scan.md) (Claude Sonnet 5);
VULN-10 and VULN-11 came from a second pass
([findings/composer-2.5-vulnerability-scan.md](findings/composer-2.5-vulnerability-scan.md), Composer
2.5). All eleven were fixed in `src/LendingMarket.sol`; regression tests (failing pre-fix, passing
post-fix) are in `test/LendingMarketSecurity.t.sol`, plus a fuzz test and an invariant test covering
the two critical accounting bugs.

| ID | Severity | Found | Exploit | Fix |
|---|---|---|---|---|
| VULN-01 | Critical | `liquidate()` computed the seized collateral amount from `repayAmount * liquidationIncentive` and never divided by the oracle price. | Any address could liquidate any unhealthy position for its entire collateral balance by repaying a trivial amount of debt — no privilege required. | Convert the incentivized repay value to collateral units by dividing through `getPrice()` before clamping to the borrower's balance. |
| VULN-02 | Critical | `supplyCollateral()` credited the caller's gross `amount`, but fee-on-transfer collateral (`STRM`, listed in `Deploy.s.sol`) delivers less than that to the contract. | Recorded collateral structurally outgrows real token holdings; whoever withdraws or gets liquidated last finds their collateral unbacked. | Measure the token actually received via balance-before/after and credit only that. |
| VULN-03 | Critical | `setOracle()` was gated by `onlyGuardian`, which also accepts `admin`, letting the lower-trust pause guardian repoint pricing. | A compromised or coerced guardian key (meant only to pause) could swap in a malicious oracle and drain the market. | Restrict `setOracle()` to `onlyAdmin`; the guardian keeps only `setPaused()`. |
| VULN-04 | High | `getPrice()` trusted the oracle answer with no staleness or positivity check. | A stalled feed, or a zero/negative answer (which wraps to a huge `uint256`), mispriced collateral for borrowing and liquidation decisions. | Reject non-positive answers and answers older than `MAX_PRICE_STALENESS` (1 hour). |
| VULN-05 | High | None of the seven `transfer`/`transferFrom` call sites checked the returned `bool`. | A token that returns `false` on failure instead of reverting could let the contract credit balances or clear debt without tokens actually moving. | Route every transfer through `_safeTransfer`/`_safeTransferFrom`, which treat `false` returns, no return data, and reverts uniformly as failure. |
| VULN-10 | High | `accrueInterest()` grew `baseBorrowIndex` on every call, even with `totalBorrowPrincipal == 0`. | Over a long borrow-free period the index could inflate with nothing backing the growth; a small enough later `borrow()` could then have its principal rounded down to zero by `_principalForBorrow` while still transferring real tokens out. | Only grow `baseBorrowIndex` when `totalBorrowPrincipal > 0`, mirroring how the supplier side already no-ops when there's nothing to accrue. |
| VULN-11 | High | Neither `borrow()` nor `withdraw()` checked that the contract actually held enough base asset before paying out; a shortfall just made the underlying token transfer revert for an unrelated reason. | Not a fund-loss bug (the transfer still reverts), but the failure was opaque, and nothing distinguished "you have no balance" from "the pool has no idle liquidity right now." | Added an explicit `InsufficientLiquidity` check against `baseToken.balanceOf(address(this))` in both functions, before any state changes. |
| VULN-06 | Medium | `withdrawCollateral()` didn't call `accrueInterest()` before its health check, unlike every other risk-changing function. | Borrowers could withdraw collateral against stale, understated debt, leaving the protocol with bad debt once interest was later accrued. | Add the missing `accrueInterest()` call, matching `borrow()`. |
| VULN-07 | Low | `supply`/`supplyCollateral`/`repay` called external tokens before updating state, and there was no reentrancy guard anywhere. | Low risk with today's tokens (no hooks on a pull-based `transferFrom`), but a future listed token with callbacks could reenter against stale state. | Added a `nonReentrant` guard (new, zero-default storage slot appended at the end of the layout) on every state-changing function, plus reordered effects-before-interaction where possible. The lock uses a `1`/`2` sentinel rather than `0`/`1` — see GAS-01 below. |
| VULN-08 | Low | `initialize()` skipped the zero-address and bounds checks that `setParameters()` enforces. | A deploy-time mistake (e.g. `admin = address(0)`) could brick a market at genesis with no on-chain guard. | Mirror `setParameters()`'s validation in `initialize()`. |
| VULN-09 | Low | `setParameters()` had no upper bound on `liquidationIncentive` or `borrowRatePerSecond`. | A governance mistake could set an incentive that seizes 100% of collateral regardless of repay size, or an unreasonable borrow rate. | Added `MAX_LIQUIDATION_INCENTIVE` (150%) and `MAX_BORROW_RATE_PER_SECOND` (~200% APR) ceilings. |

### Custom errors

Not a security fix — applied while the contract was already open for the vulnerability work.
Every `require(condition, "string")` in `LendingMarket.sol` was replaced with a named custom
error:

```solidity
// before
require(msg.sender == admin, "not admin");

// after
error NotAdmin();
if (msg.sender != admin) revert NotAdmin();
```

**Why:** since Solidity 0.8.4, custom errors are the modern pattern. A string `require` stores and
returns the full message in the revert payload; `revert NotAdmin()` returns a 4-byte selector
(plus optional ABI-encoded args). That means cheaper failures, slightly smaller bytecode, and
cleaner matching in tests via `vm.expectRevert(LendingMarket.NotAdmin.selector)` instead of
string compares. The proxy (`TransparentUpgradeableProxy.sol`) was left on string `require`s —
out of scope for this pass.

### Reviewed and deferred

The Composer 2.5 scan also raised four items that were consciously **not** fixed. None of them are
fund-loss bugs; they're accepted risk or out of scope for now:

- **Oracle round completeness.** `getPrice()` checks positivity (VULN-04) and staleness (VULN-04),
  but not `answeredInRound >= roundId`. Left out because the mock oracle used across the test suite
  doesn't model multi-round Chainlink semantics; adding the check would be untested. Revisit once a
  real aggregator is wired in. (Surfaced in the Composer 2.5 scan; positivity/staleness already
  covered by VULN-04.)
- **`setParameters()` can instantly render positions unhealthy.** No on-chain check requires
  positions to stay healthy after a parameter change, and there's no timelock. This is an
  operational risk, not a code bug — a strict on-chain health gate could itself block legitimate,
  urgent de-risking, so it remains an accepted governance responsibility. (Composer 2.5 scan.)
- **`TransparentUpgradeableProxy` isn't a fully spec-compliant transparent proxy.** Its fallback
  delegatecalls for every caller, including the proxy admin, instead of routing admin calls
  exclusively to `upgradeTo`/`implementation`/`proxyAdmin`. This file has been out of scope for
  every fix pass so far; a selector collision is theoretically possible but very low risk with the
  current, small admin surface. (Composer 2.5 scan.)
- **No `_disableInitializers()`-style guard on the bare implementation.** Calling `initialize()`
  directly on an un-proxied `LendingMarket` deployment is still possible. Low severity since the
  contract has no `selfdestruct` or other implementation-only dangerous logic, but worth closing
  for defense-in-depth in a future pass. (Composer 2.5 scan.)

## Gas optimizations

Candidate optimizations, before/after code, and **measured** (not estimated) gas deltas for each
are documented in [findings/gas-optimization-suggestions.md](findings/gas-optimization-suggestions.md).
Only the highest-value one has been applied so far:

- **GAS-01 — reentrancy lock sentinel.** `_reentrancyLock` used to rest at `0` between calls, so
  every `nonReentrant`-guarded call paid for an expensive cold zero→nonzero `SSTORE` to lock it.
  It now uses a `1` (`_NOT_ENTERED`) / `2` (`_ENTERED`) sentinel instead, so after the very first
  call in the contract's lifetime the slot never returns to zero, and every subsequent lock/unlock
  is a cheap nonzero-to-nonzero write. The zero-default is still treated as unlocked, so
  already-initialized markets self-heal into the new scheme on their first call with no migration
  step, exactly like the guard's original zero-default design. Measured saving: **~17,100 gas per
  call**, i.e. 13–59% off the gas cost of every state-changing function in the contract
  (`supply`, `withdraw`, `supplyCollateral`, `withdrawCollateral`, `borrow`, `repay`, `liquidate`,
  `withdrawReserves`), applied to both successful calls and ones that later revert.

The remaining candidates in `findings/gas-optimization-suggestions.md` (deduping the debt/health
recomputation in `liquidate()`, caching repeated index reads in `accrueInterest()`/`repay()`) are
smaller, real wins that haven't been applied yet, plus one (caching + `unchecked` arithmetic in
`withdraw()`/`withdrawCollateral()`) that was measured and found not to be worth doing.

## Proxy upgrade

Stretch item from the brief. Live markets hold user balances in the proxy's storage, so a shippable
fix must be an **append-only** layout change: never reorder, remove, or retype existing slots.

Verified with `forge inspect`:

| Slot | `LendingMarketOriginal` | `LendingMarket` |
|---|---|---|
| 0–13 | wiring, indices, totals, risk params | identical |
| 14–16 | `supplyPrincipal` / `borrowPrincipal` / `collateralBalance` | identical |
| 17 | `paused` + `_initialized` (packed) | identical |
| 18 | — | `_reentrancyLock` (new) |
| 19–20 | — | `reserveFactor`, `reserves` (new) |

`test/LendingMarketUpgrade.t.sol` deploys a proxy against `LendingMarketOriginal`, seeds a supplier
and a borrower, accrues interest so indices move off `1e18`, snapshots every live-relevant field,
calls `upgradeTo(LendingMarket)`, and asserts the snapshot is byte-identical. Appended slots come
up as zero (so listed markets keep old behavior until governance sets a reserve factor). It then
exercises a post-upgrade withdraw, `setReserveFactor`, and a price-correct liquidation.

For a staging/mainnet cutover, `script/Upgrade.s.sol` deploys a fresh `LendingMarket` and points an
existing proxy at it:

```bash
PROXY=0x... forge script script/Upgrade.s.sol:Upgrade --broadcast --private-key $ADMIN_KEY
```
