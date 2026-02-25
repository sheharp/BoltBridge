# BoltBridge

Cross-chain AMM bridging Lightning Network liquidity into the Stacks DeFi stack. BoltBridge enables instant synthetic swaps with off-chain payment finality by combining a constant-product AMM with a quorum-based oracle network that attests to completed Lightning payments.

---

## Features

- **Lightning-to-Stacks bridge (inbound):** Submit a Lightning payment hash and receive STX or synthetic xBTC on Stacks once a quorum of oracles attests to the HTLC preimage.
- **Stacks-to-Lightning bridge (outbound):** Lock STX on-chain and let a relay node pay the corresponding Lightning invoice, with an automatic refund if the payment expires.
- **Constant-product AMM:** STX/synthetic-xBTC pools priced via `x * y = k` with configurable per-pool fees.
- **Synthetic xBTC:** On-chain xBTC balances minted from settled Lightning payments, transferable between principals and usable in the AMM.
- **Oracle price feed:** Registered oracles maintain a BTC/STX satoshi price used for invoice-to-microSTX conversion.
- **LP fee accrual:** Swap fees split between liquidity providers (0.30%) and the protocol (0.05%), claimable at any time.
- **Emergency pause:** Owner can halt all user-facing operations instantly.

---

## Architecture

```
Lightning Network
      |
      | HTLC payment (r-hash + preimage)
      v
  Off-chain Oracle Relay Nodes (min. 3-of-7 quorum)
      |
      | attest-payment (preimage submitted on-chain)
      v
  BoltBridge Contract (Stacks)
      |
      +-- settle-payment --> STX transfer or synthetic xBTC mint
      |
      +-- AMM pools (STX <-> xBTC, x*y=k)
      |
      +-- bridge-out --> relay pays Lightning invoice
```

---

## Contract Functions

### Governance

| Function | Parameters | Description |
|---|---|---|
| `set-paused` | `paused bool` | Pause or unpause the contract. Owner only. |
| `add-oracle` | `oracle principal` | Register a new oracle address. Max 7 oracles. Owner only. |
| `remove-oracle` | `oracle principal` | Deregister an existing oracle. Owner only. |
| `update-btc-price` | `sats-per-stx uint` | Update the BTC/STX price feed in satoshis per whole STX. Oracle only. |
| `withdraw-protocol-fees` | `recipient principal` | Transfer accumulated protocol fees to a recipient. Owner only. |

### Pool Management

| Function | Parameters | Description |
|---|---|---|
| `create-pool` | `initial-stx uint`, `initial-xbtc uint`, `fee-bps uint` | Create a new STX/xBTC AMM pool with an initial seed deposit. Fee capped at 5% (500 bps). Owner only. |
| `add-liquidity` | `pool-id uint`, `stx-amount uint`, `min-shares uint` | Deposit STX proportional to the current pool ratio and receive LP shares. The xBTC side is computed and tracked synthetically. |
| `remove-liquidity` | `pool-id uint`, `shares uint`, `min-stx uint`, `min-xbtc uint` | Burn LP shares and withdraw a proportional share of STX and synthetic xBTC reserves. |
| `claim-fees` | `pool-id uint` | Withdraw accumulated LP swap fee rewards proportional to share ownership. |

### AMM Swap

| Function | Parameters | Description |
|---|---|---|
| `swap` | `pool-id uint`, `amount-in uint`, `min-amount-out uint`, `stx-to-xbtc bool` | Execute an on-chain swap. `stx-to-xbtc=true` deposits STX and credits synthetic xBTC; `false` does the reverse. Reverts if output falls below `min-amount-out`. |

### Read-only Queries

| Function | Parameters | Description |
|---|---|---|
| `get-swap-quote` | `pool-id uint`, `amount-in uint`, `stx-to-xbtc bool` | Returns the expected output amount for a swap without mutating state. |
| `get-payment` | `payment-hash (buff 32)` | Returns the full payment record for a given r-hash. |
| `get-pool` | `pool-id uint` | Returns pool reserves, shares, fee, and active status. |
| `get-lp-shares` | `pool-id uint`, `provider principal` | Returns the LP share balance for a provider in a pool. |
| `get-xbtc-balance` | `who principal` | Returns the synthetic xBTC balance for a principal. |
| `get-btc-price` | — | Returns the current BTC price in satoshis per STX. |
| `get-oracle-count` | — | Returns the number of registered oracles. |
| `get-protocol-fees` | — | Returns accumulated protocol fees in microSTX. |
| `is-oracle` | `who principal` | Returns true if the given principal is a registered oracle. |
| `is-paused` | — | Returns the current pause state. |
| `sats-to-ustx` | `sats uint` | Converts a satoshi amount to microSTX using the current price feed. |

### Lightning Bridge — Inbound (Lightning to Stacks)

| Function | Parameters | Description |
|---|---|---|
| `submit-payment` | `payment-hash (buff 32)`, `amount-sats uint`, `recipient principal`, `asset-out uint` | Register a pending Lightning payment for oracle review. `asset-out` is `u0` for STX or `u1` for synthetic xBTC. Anyone can call this. |
| `attest-payment` | `payment-hash (buff 32)`, `preimage (buff 32)` | Oracle submits the HTLC preimage. `sha256(preimage)` must equal `payment-hash`. Settlement fires automatically when quorum (3 attestations) is reached. |
| `force-settle` | `payment-hash (buff 32)` | Manually trigger settlement for a payment that has reached quorum but was not auto-settled. |

### Lightning Bridge — Outbound (Stacks to Lightning)

| Function | Parameters | Description |
|---|---|---|
| `bridge-out` | `invoice-hash (buff 32)`, `amount-stx uint`, `recipient-lnaddr (string-ascii 128)` | Lock STX on-chain and signal the off-chain relay to pay the corresponding Lightning invoice. `recipient-lnaddr` is off-chain metadata for relay routing. |
| `refund-bridge-out` | `invoice-hash (buff 32)` | Reclaim locked STX for a `bridge-out` payment that was never settled and has exceeded the 144-block TTL (~24 hours). |

### Synthetic xBTC

| Function | Parameters | Description |
|---|---|---|
| `transfer-xbtc` | `amount uint`, `sender principal`, `recipient principal` | Transfer synthetic xBTC between principals. Caller must be the sender. |

---

## Error Reference

| Code | Constant | Meaning |
|---|---|---|
| u100 | `ERR-NOT-OWNER` | Caller is not the contract owner |
| u101 | `ERR-NOT-ORACLE` | Caller is not a registered oracle |
| u102 | `ERR-ALREADY-ORACLE` | Principal is already a registered oracle |
| u103 | `ERR-ORACLE-QUORUM` | Reserved quorum-related error |
| u104 | `ERR-PAYMENT-USED` | Payment hash already settled or used |
| u105 | `ERR-PAYMENT-NOT-FOUND` | No payment record for the given hash |
| u106 | `ERR-PAYMENT-EXPIRED` | Payment TTL has passed |
| u107 | `ERR-INSUFFICIENT-RESERVE` | Pool or contract reserve is too low |
| u108 | `ERR-ZERO-AMOUNT` | Amount must be greater than zero |
| u109 | `ERR-SLIPPAGE` | Output is below the caller's minimum |
| u110 | `ERR-POOL-EXISTS` | Pool ID already exists |
| u111 | `ERR-POOL-NOT-FOUND` | No pool found for the given ID |
| u112 | `ERR-INVALID-TOKEN` | Unrecognized asset-out identifier |
| u113 | `ERR-INSUFFICIENT-LP` | Caller does not hold enough LP shares |
| u114 | `ERR-PAUSED` | Contract is paused |
| u115 | `ERR-INVALID-PREIMAGE` | sha256(preimage) does not match payment-hash |
| u116 | `ERR-QUORUM-NOT-MET` | Attestation count has not reached the required quorum |
| u117 | `ERR-ALREADY-ATTESTED` | Oracle has already attested this payment |
| u118 | `ERR-MAX-ORACLES` | Oracle registry is full (max 7) |
| u119 | `ERR-INVALID-FEE` | Fee exceeds the 500 bps cap |
| u120 | `ERR-SETTLEMENT-PENDING` | TTL has not expired yet; refund not available |

---

## Protocol Parameters

| Parameter | Value | Description |
|---|---|---|
| `ORACLE-QUORUM` | 3 | Minimum oracle attestations to settle a payment |
| `MAX-ORACLES` | 7 | Maximum registered oracles at one time |
| `LP-FEE-BPS` | 30 | LP swap fee (0.30%) |
| `PROTOCOL-FEE-BPS` | 5 | Protocol swap fee (0.05%) |
| `PAYMENT-TTL-BLOCKS` | 144 | Blocks before a pending payment expires (~24 hours) |
| `PRECISION` | 1,000,000 | 6-decimal precision constant for share math |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.x or later
- Node.js 18+ (optional, for off-chain relay scripts)

### Clone and initialize

```bash
git clone https://github.com/your-org/boltbridge.git
cd boltbridge
clarinet check
```

### Run tests

```bash
clarinet test
```

### Start a local Clarinet console

```bash
clarinet console
```

---

## Deployment

### 1. Configure your network

Edit `settings/Devnet.toml` (or `Testnet.toml` / `Mainnet.toml`) to set your deployer account and node endpoints.

### 2. Deploy to devnet

```bash
clarinet deployments generate --devnet
clarinet deployments apply --devnet
```

### 3. Deploy to testnet

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

### 4. Deploy to mainnet

```bash
clarinet deployments generate --mainnet
clarinet deployments apply --mainnet
```

Clarinet will use the deployment plan files in `deployments/` to sequence contract publishing. Confirm the deployer address has sufficient STX to cover transaction fees before applying.

---

## Post-Deployment Setup

After deploying, complete the following steps before opening the bridge to users.

**Register oracles.** Call `add-oracle` for each relay node principal that will attest Lightning payments. A minimum of three oracles must be registered before any payment can reach quorum.

```clarity
(contract-call? .boltbridge add-oracle 'SP_ORACLE_1)
(contract-call? .boltbridge add-oracle 'SP_ORACLE_2)
(contract-call? .boltbridge add-oracle 'SP_ORACLE_3)
```

**Set the initial BTC price.** One of the registered oracles must set the satoshi/STX price before any Lightning-to-Stacks bridging can be processed.

```clarity
(contract-call? .boltbridge update-btc-price u150)
```

**Create a liquidity pool.** The owner seeds the first STX/xBTC pool. The fee must be expressed in basis points (e.g., `u30` = 0.30%).

```clarity
(contract-call? .boltbridge create-pool u10000000000 u1000000 u30)
```

---

## Security Considerations

- The contract uses a re-entrancy guard pattern: payments are marked `settled` before any STX transfer or xBTC mint occurs in `settle-payment`.
- Oracle quorum is enforced per-payment via the `attestations` map; a single oracle cannot double-attest.
- All user-facing functions check `contract-paused` and will revert with `ERR-PAUSED` if the owner has halted the contract.
- Synthetic xBTC balances are purely internal and are not backed 1:1 by on-chain BTC. The BTC/STX price used for settlement depends entirely on oracle integrity.
- `CONTRACT-OWNER` is set to `tx-sender` at deploy time and cannot be changed after deployment. Use a multi-sig deployer address in production.

---

## License

MIT