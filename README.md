# Caravan — Trade Finance Escrow

A Clarity smart contract for purchase order financing, invoice factoring holds, and supplier payment protection on the Stacks blockchain. Caravan enables trustless, on-chain trade finance primitives for global supply chains, removing the need for intermediary banks or paper-based processes.

---

## Table of Contents

- [Overview](#overview)
- [Architecture](#architecture)
- [Roles](#roles)
- [Lifecycle Flows](#lifecycle-flows)
  - [Purchase Order Flow](#purchase-order-flow)
  - [Invoice Factoring Flow](#invoice-factoring-flow)
- [Contract Reference](#contract-reference)
  - [Admin Functions](#admin-functions)
  - [Purchase Order Escrow Functions](#purchase-order-escrow-functions)
  - [Invoice Factoring Hold Functions](#invoice-factoring-hold-functions)
  - [Read-Only Functions](#read-only-functions)
- [Status Codes](#status-codes)
- [Error Codes](#error-codes)
- [Protocol Fee](#protocol-fee)
- [Installation](#installation)
- [Testing](#testing)
- [Deployment](#deployment)

---

## Overview

Caravan is a trade finance escrow contract deployed on Stacks. It provides two complementary financial instruments:

**Purchase Order Financing** — A buyer locks STX into escrow when issuing a purchase order. The supplier confirms shipment and the buyer confirms receipt, at which point funds are automatically released. If a dispute arises, a pre-registered arbiter adjudicates the outcome. If the supplier fails to ship before the deadline, the buyer can reclaim the full amount.

**Invoice Factoring Holds** — A factor (third-party financing entity) advances funds directly to a supplier against an outstanding receivable. The buyer later settles the invoice by paying the face value on-chain, with net proceeds released to the factor. If the buyer fails to pay before the deadline, the factor records the hold as reclaimed to support off-chain legal recourse.

All fund movements are denominated in microSTX and settled on the Stacks blockchain. Document authenticity is verified through SHA-256 hashes of off-chain purchase order and invoice documents anchored in contract storage.

---

## Architecture

```
┌──────────────────────────────────────────────────┐
│                    Caravan                       │
│                                                  │
│  po-escrows (map)        invoice-holds (map)     │
│  ─────────────────        ──────────────────     │
│  escrow-id -> {           invoice-id -> {        │
│    buyer                    supplier             │
│    supplier                 buyer                │
│    arbiter                  factor               │
│    amount                   face-value           │
│    description-hash         advance-amount       │
│    deadline                 discount-rate-bps    │
│    status                   invoice-hash         │
│    ...                      deadline             │
│  }                          status               │
│                             ...                  │
│                           }                      │
│                                                  │
│  arbiters (map)          protocol-fee-bps (var)  │
└──────────────────────────────────────────────────┘
```

All balances are held by the contract principal between state transitions. The contract never holds funds that are not attributable to an active escrow or invoice hold.

---

## Roles

| Role | Description |
|---|---|
| **Contract Owner** | The deploying principal. Registers arbiters, sets the protocol fee, sets the fee recipient, and can pause the contract. |
| **Buyer** | Creates purchase order escrows and pays invoice face values. |
| **Supplier** | Fulfills purchase orders and receives advances from factors. |
| **Factor** | Advances capital to suppliers against receivables; collects face value from buyers at settlement. |
| **Arbiter** | A contract-owner-registered principal that resolves disputes between buyers and suppliers. |

---

## Lifecycle Flows

### Purchase Order Flow

```
Buyer                 Supplier               Arbiter
  |                      |                      |
  |-- create-po-escrow -->|                      |
  |   (STX locked)        |                      |
  |                       |                      |
  |<-- confirm-shipment --|                      |
  |                       |                      |
  |-- confirm-receipt --->|                      |
  |   (payment released)  |                      |
  |                       |                      |
  |        --- OR ---      |                      |
  |                       |                      |
  |-- raise-po-dispute -->|                      |
  |         OR            |                      |
  |<-- raise-po-dispute --|                      |
  |                       |--- resolve-po-dispute|
  |                       |    (arbiter decides) |
  |                       |                      |
  |        --- OR ---      |                      |
  |                       |                      |
  | (deadline passes, no shipment)               |
  |-- reclaim-po-escrow                          |
  |   (full amount returned)                     |
  |                       |                      |
  |        --- OR ---      |                      |
  |                       |                      |
  |-- cancel-po-escrow                           |
  |   (before supplier ships)                    |
```

### Invoice Factoring Flow

```
Factor                Supplier               Buyer
  |                      |                      |
  |-- create-invoice-hold|                      |
  |   (advance locked)    |                      |
  |   advance paid ------>|                      |
  |                       |                      |
  |                       |              pay-invoice
  |<------------------------------------ face-value
  |   net released        |                      |
  |                       |                      |
  |        --- OR ---      |                      |
  |                       |                      |
  | (deadline passes, no payment)                |
  |-- reclaim-invoice-advance                    |
  |   (off-chain recourse)                       |
  |                       |                      |
  |        --- OR ---      |                      |
  |                       |                      |
  |-- raise-invoice-dispute OR                   |
  |<------- raise-invoice-dispute                |
  |   (state frozen pending resolution)          |
```

---

## Contract Reference

### Admin Functions

---

#### `set-paused`

```clarity
(define-public (set-paused (paused bool)))
```

Pauses or unpauses the contract. When paused, all state-modifying functions revert with `ERR-PAUSED`. Callable only by the contract owner.

| Parameter | Type | Description |
|---|---|---|
| `paused` | `bool` | `true` to pause, `false` to unpause |

**Returns:** `(ok bool)`

---

#### `set-protocol-fee`

```clarity
(define-public (set-protocol-fee (fee-bps uint)))
```

Sets the protocol fee in basis points. The maximum allowable fee is 500 bps (5%). Callable only by the contract owner.

| Parameter | Type | Description |
|---|---|---|
| `fee-bps` | `uint` | Fee in basis points, e.g. `30` = 0.30% |

**Returns:** `(ok bool)`

---

#### `set-fee-recipient`

```clarity
(define-public (set-fee-recipient (recipient principal)))
```

Updates the address that receives collected protocol fees. Callable only by the contract owner.

| Parameter | Type | Description |
|---|---|---|
| `recipient` | `principal` | Stacks address to receive fees |

**Returns:** `(ok bool)`

---

#### `register-arbiter`

```clarity
(define-public (register-arbiter (arbiter principal)))
```

Adds a principal to the set of approved arbiters. Arbiters must be registered before they can be named in a PO escrow. Callable only by the contract owner.

| Parameter | Type | Description |
|---|---|---|
| `arbiter` | `principal` | Address to register as an arbiter |

**Returns:** `(ok bool)`

---

#### `revoke-arbiter`

```clarity
(define-public (revoke-arbiter (arbiter principal)))
```

Removes a principal from the set of approved arbiters. Does not affect in-flight escrows that already reference the arbiter. Callable only by the contract owner.

| Parameter | Type | Description |
|---|---|---|
| `arbiter` | `principal` | Address to revoke |

**Returns:** `(ok bool)`

---

### Purchase Order Escrow Functions

---

#### `create-po-escrow`

```clarity
(define-public (create-po-escrow
    (amount           uint)
    (supplier         principal)
    (arbiter          principal)
    (deadline         uint)
    (description-hash (buff 32))
  ))
```

Creates a new purchase order escrow. The caller (buyer) transfers `amount` microSTX to the contract. The arbiter must already be registered. Returns the new escrow ID.

| Parameter | Type | Description |
|---|---|---|
| `amount` | `uint` | microSTX to lock in escrow |
| `supplier` | `principal` | Expected fulfilling party |
| `arbiter` | `principal` | Registered arbiter for dispute resolution |
| `deadline` | `uint` | Stacks block height after which the buyer may reclaim |
| `description-hash` | `(buff 32)` | SHA-256 hash of the purchase order document |

**Returns:** `(ok uint)` — the assigned escrow ID

**Preconditions:**
- Contract must not be paused
- `amount` must be greater than zero
- `deadline` must be a future block height
- `arbiter` must be a registered arbiter

---

#### `confirm-shipment`

```clarity
(define-public (confirm-shipment (escrow-id uint)))
```

Called by the supplier to record that goods have been shipped. Advances the escrow from `FUNDED` to `SHIPPED` status.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to update |

**Returns:** `(ok true)`

**Preconditions:**
- Caller must be the named supplier
- Escrow must be in `FUNDED` status
- Current block height must not exceed the deadline

---

#### `confirm-receipt`

```clarity
(define-public (confirm-receipt (escrow-id uint)))
```

Called by the buyer to acknowledge receipt of goods. Releases the escrowed amount to the supplier minus the protocol fee, and sends the fee to the fee recipient. Advances the escrow to `COMPLETED` status.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to complete |

**Returns:** `(ok true)`

**Preconditions:**
- Caller must be the named buyer
- Escrow must be in `SHIPPED` status

---

#### `raise-po-dispute`

```clarity
(define-public (raise-po-dispute (escrow-id uint)))
```

Raises a dispute on a PO escrow. Either the buyer or the supplier may call this function. Moves the escrow to `DISPUTED` status and records the disputing party.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to dispute |

**Returns:** `(ok true)`

**Preconditions:**
- Caller must be the buyer or supplier
- Escrow must be in `FUNDED` or `SHIPPED` status

---

#### `resolve-po-dispute`

```clarity
(define-public (resolve-po-dispute (escrow-id uint) (release-to-supplier bool)))
```

Called by the assigned arbiter to resolve a disputed PO escrow. If `release-to-supplier` is `true`, the payout (amount minus fee) goes to the supplier. If `false`, it is returned to the buyer. The protocol fee is always collected.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the disputed escrow |
| `release-to-supplier` | `bool` | `true` to pay supplier, `false` to refund buyer |

**Returns:** `(ok true)`

**Preconditions:**
- Caller must be the arbiter named in the escrow
- Escrow must be in `DISPUTED` status

---

#### `reclaim-po-escrow`

```clarity
(define-public (reclaim-po-escrow (escrow-id uint)))
```

Called by the buyer to recover locked funds after the deadline has passed and the supplier has not confirmed shipment. The full escrowed amount is returned with no protocol fee deducted.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to reclaim |

**Returns:** `(ok true)`

**Preconditions:**
- Caller must be the buyer
- Escrow must be in `FUNDED` status
- Current block height must be past the deadline

---

#### `cancel-po-escrow`

```clarity
(define-public (cancel-po-escrow (escrow-id uint)))
```

Called by the buyer to cancel an escrow before the supplier has confirmed shipment. The full amount is returned with no fee deducted. Only callable while the escrow is in `FUNDED` status.

| Parameter | Type | Description |
|---|---|---|
| `escrow-id` | `uint` | ID of the escrow to cancel |

**Returns:** `(ok true)`

**Preconditions:**
- Caller must be the buyer
- Escrow must be in `FUNDED` status

---

### Invoice Factoring Hold Functions

---

#### `create-invoice-hold`

```clarity
(define-public (create-invoice-hold
    (supplier           principal)
    (buyer              principal)
    (face-value         uint)
    (advance-amount     uint)
    (discount-rate-bps  uint)
    (deadline           uint)
    (invoice-hash       (buff 32))
  ))
```

Creates a new invoice factoring hold. The caller (factor) transfers `advance-amount` microSTX to the contract, which is immediately forwarded to the supplier. Returns the new invoice ID.

| Parameter | Type | Description |
|---|---|---|
| `supplier` | `principal` | Party that delivered goods or services |
| `buyer` | `principal` | Obligor on the invoice |
| `face-value` | `uint` | Total invoice amount the buyer owes (microSTX) |
| `advance-amount` | `uint` | Amount the factor advances now; must be <= `face-value` |
| `discount-rate-bps` | `uint` | Factor's effective yield in basis points (informational) |
| `deadline` | `uint` | Stacks block height by which buyer must pay |
| `invoice-hash` | `(buff 32)` | SHA-256 hash of the invoice document |

**Returns:** `(ok uint)` — the assigned invoice ID

**Preconditions:**
- Contract must not be paused
- `advance-amount` must be greater than zero
- `face-value` must be greater than or equal to `advance-amount`
- `deadline` must be a future block height
- `discount-rate-bps` must be less than 10000

---

#### `pay-invoice`

```clarity
(define-public (pay-invoice (invoice-id uint)))
```

Called by the buyer to settle an invoice. The buyer transfers `face-value` microSTX to the contract. The net amount (face value minus protocol fee) is released to the factor, and the protocol fee is sent to the fee recipient. Moves the hold to `PAID` status.

| Parameter | Type | Description |
|---|---|---|
| `invoice-id` | `uint` | ID of the invoice to pay |

**Returns:** `(ok true)`

**Preconditions:**
- Caller must be the named buyer
- Invoice must be in `ACTIVE` status
- Current block height must not exceed the deadline

---

#### `reclaim-invoice-advance`

```clarity
(define-public (reclaim-invoice-advance (invoice-id uint)))
```

Called by the factor after the deadline has passed on an unpaid invoice. Because the advance was already disbursed to the supplier at creation, no on-chain funds are transferred. This status transition records the default for off-chain legal and credit recourse tracking.

| Parameter | Type | Description |
|---|---|---|
| `invoice-id` | `uint` | ID of the overdue invoice hold |

**Returns:** `(ok true)`

**Preconditions:**
- Caller must be the factor
- Invoice must be in `ACTIVE` status
- Current block height must be past the deadline

---

#### `raise-invoice-dispute`

```clarity
(define-public (raise-invoice-dispute (invoice-id uint)))
```

Raises a dispute on an active invoice hold. Any participant (buyer, supplier, or factor) may call this function. Moves the hold to `DISPUTED` status, pausing further state transitions.

| Parameter | Type | Description |
|---|---|---|
| `invoice-id` | `uint` | ID of the invoice hold to dispute |

**Returns:** `(ok true)`

**Preconditions:**
- Caller must be the buyer, supplier, or factor on the invoice
- Invoice must be in `ACTIVE` status

---

### Read-Only Functions

| Function | Parameters | Returns | Description |
|---|---|---|---|
| `get-po-escrow` | `escrow-id: uint` | `(optional {...})` | Returns the full record of a PO escrow |
| `get-invoice-hold` | `invoice-id: uint` | `(optional {...})` | Returns the full record of an invoice hold |
| `get-next-escrow-id` | — | `uint` | Returns the next available escrow ID |
| `get-next-invoice-id` | — | `uint` | Returns the next available invoice ID |
| `get-protocol-fee-bps` | — | `uint` | Returns the current protocol fee in basis points |
| `get-fee-recipient` | — | `principal` | Returns the current fee recipient address |
| `get-is-paused` | — | `bool` | Returns whether the contract is currently paused |
| `get-is-arbiter` | `who: principal` | `bool` | Returns whether the given principal is a registered arbiter |
| `get-buyer-escrow-count` | `buyer: principal` | `uint` | Returns the number of PO escrows created by a buyer |
| `get-supplier-invoice-count` | `supplier: principal` | `uint` | Returns the number of invoice holds for a supplier |
| `quote-fee` | `amount: uint` | `uint` | Calculates the protocol fee for a given gross amount in microSTX |
| `is-po-deadline-passed` | `escrow-id: uint` | `bool` | Returns whether the deadline for a PO escrow has passed |
| `is-invoice-deadline-passed` | `invoice-id: uint` | `bool` | Returns whether the deadline for an invoice hold has passed |

---

## Status Codes

### Purchase Order Escrow Statuses

| Constant | Value | Description |
|---|---|---|
| `STATUS-PO-FUNDED` | `u1` | Buyer has locked funds; awaiting shipment confirmation |
| `STATUS-PO-SHIPPED` | `u2` | Supplier has confirmed shipment; awaiting receipt confirmation |
| `STATUS-PO-COMPLETED` | `u3` | Buyer confirmed receipt; payment released to supplier |
| `STATUS-PO-DISPUTED` | `u4` | A dispute has been raised; awaiting arbiter resolution |
| `STATUS-PO-RESOLVED` | `u5` | Arbiter has resolved the dispute; funds distributed |
| `STATUS-PO-RECLAIMED` | `u6` | Buyer reclaimed funds after deadline passed without shipment |
| `STATUS-PO-CANCELLED` | `u7` | Buyer cancelled the escrow before shipment |

### Invoice Hold Statuses

| Constant | Value | Description |
|---|---|---|
| `STATUS-INV-ACTIVE` | `u1` | Invoice hold is open; advance has been paid to supplier |
| `STATUS-INV-PAID` | `u2` | Buyer has paid face value; net released to factor |
| `STATUS-INV-RECLAIMED` | `u3` | Deadline passed without payment; factor has recorded default |
| `STATUS-INV-DISPUTED` | `u4` | A dispute has been raised; state frozen |
| `STATUS-INV-RESOLVED` | `u5` | Dispute has been resolved |

---

## Error Codes

| Constant | Code | Triggered When |
|---|---|---|
| `ERR-NOT-OWNER` | `u100` | Caller is not the contract owner |
| `ERR-NOT-BUYER` | `u101` | Caller is not the buyer on the escrow or invoice |
| `ERR-NOT-SUPPLIER` | `u102` | Caller is not the supplier on the escrow |
| `ERR-NOT-FACTOR` | `u103` | Caller is not the factor on the invoice hold |
| `ERR-NOT-ARBITER` | `u104` | Caller is not the assigned arbiter |
| `ERR-NOT-PARTICIPANT` | `u105` | Caller is not any named participant on the record |
| `ERR-ESCROW-NOT-FOUND` | `u110` | No PO escrow exists for the given ID |
| `ERR-INVOICE-NOT-FOUND` | `u111` | No invoice hold exists for the given ID |
| `ERR-INVALID-AMOUNT` | `u120` | Amount is zero or advance exceeds face value |
| `ERR-INVALID-DEADLINE` | `u121` | Deadline is not a future block height |
| `ERR-INVALID-STATUS` | `u130` | The record is not in the required status for this operation |
| `ERR-DEADLINE-NOT-PASSED` | `u131` | Action requires the deadline to have passed, but it has not |
| `ERR-DEADLINE-PASSED` | `u132` | Action requires the deadline to be in the future, but it has passed |
| `ERR-ALREADY-REGISTERED` | `u140` | Arbiter is already in the registered set |
| `ERR-NOT-REGISTERED` | `u141` | Arbiter is not in the registered set |
| `ERR-PAUSED` | `u160` | Contract is currently paused |
| `ERR-FEE-TOO-HIGH` | `u161` | Proposed fee exceeds the 500 bps maximum, or discount rate >= 10000 |

---

## Protocol Fee

The protocol collects a fee on each successful payment release. The fee is expressed in basis points where 10000 = 100%.

- Default fee: `30` bps (0.30%)
- Maximum fee: `500` bps (5.00%)

**Fee is collected on:**
- `confirm-receipt` — deducted from the escrowed amount before paying the supplier
- `resolve-po-dispute` — deducted regardless of which party the arbiter favors
- `pay-invoice` — deducted from the face value before releasing net proceeds to the factor

**Fee is not collected on:**
- `reclaim-po-escrow` — full amount returned to buyer
- `cancel-po-escrow` — full amount returned to buyer
- `reclaim-invoice-advance` — no on-chain transfer occurs

Use `quote-fee` to calculate the expected fee for any gross amount before submitting a transaction.

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for test scripts)
- A funded Stacks wallet for testnet or mainnet deployment

### Install Clarinet

```bash
# macOS
brew install clarinet

# Linux / WSL
curl -L https://github.com/hirosystems/clarinet/releases/latest/download/clarinet-linux-x64-glibc.tar.gz | tar xz
sudo mv clarinet /usr/local/bin
```

Verify the installation:

```bash
clarinet --version
```

### Clone the Repository

```bash
git clone https://github.com/your-org/caravan.git
cd caravan
```

### Project Structure

```
caravan/
├── contracts/
│   └── caravan.clar
├── tests/
│   └── caravan.test.ts
├── settings/
│   ├── Devnet.toml
│   ├── Testnet.toml
│   └── Mainnet.toml
└── Clarinet.toml
```

### Check the Project

```bash
clarinet check
```

This validates all contracts for syntax and type errors.

---

## Testing

### Run the Full Test Suite

```bash
clarinet test
```

### Run a Specific Test File

```bash
clarinet test tests/caravan.test.ts
```

### Launch the Interactive REPL

Use the REPL to manually exercise functions against a local devnet:

```bash
clarinet console
```

Example REPL session:

```clarity
;; Register an arbiter
(contract-call? .caravan register-arbiter 'ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG)

;; Create a PO escrow (buyer locks 1 STX = 1,000,000 microSTX)
(contract-call? .caravan create-po-escrow
  u1000000
  'ST2JHG361ZXG51QTKY2NQCVBPPRRE2KZB1HR05NNC
  'ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG
  u200
  0x9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08
)

;; Read back the escrow
(contract-call? .caravan get-po-escrow u1)

;; Quote the protocol fee for 1 STX
(contract-call? .caravan quote-fee u1000000)
```

---

## Deployment

### 1. Configure Network Settings

Edit `settings/Testnet.toml` or `settings/Mainnet.toml` with your deployer key and network RPC endpoint.

```toml
[network]
name = "testnet"
node_rpc_address = "https://api.testnet.hiro.so"

[accounts.deployer]
mnemonic = "your twelve or twenty-four word mnemonic phrase here ..."
```

### 2. Deploy to Testnet

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

Clarinet will display the deployed contract address, for example:

```
ST1PQHQKV0RJXZFY1DGX8MNSNYVE3VGZJSRTPGZGM.caravan
```

### 3. Register an Arbiter Post-Deployment

After deployment, register at least one arbiter before any escrow can be created. Use the Hiro web wallet, the Stacks CLI, or a script:

```bash
stx call ST1PQHQKV0RJXZFY1DGX8MNSNYVE3VGZJSRTPGZGM.caravan register-arbiter \
  -a '(principal "ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG")' \
  --testnet \
  --key your-private-key
```

### 4. Deploy to Mainnet

```bash
clarinet deployments generate --mainnet
clarinet deployments apply --mainnet
```

Review the generated deployment plan carefully before applying it to mainnet. Ensure the `protocol-fee-bps`, `fee-recipient`, and initial arbiter registrations are correct before your first transaction.

### 5. Verify Deployment

Confirm the contract is live and read the initial state:

```bash
clarinet deployments check --mainnet
```

Or query the read-only functions directly via the Stacks API:

```
GET https://api.mainnet.hiro.so/v2/contracts/call-read/
    <deployer-address>/caravan/get-is-paused
```

---

## Security Considerations

- The contract owner key controls pausing, fee parameters, and arbiter registration. Use a multisig or hardware wallet for the deployer address in production.
- Arbiters are trusted to adjudicate disputes fairly. Vet all arbiters before registration and maintain the ability to revoke compromised arbiter keys.
- `description-hash` and `invoice-hash` fields bind on-chain state to off-chain documents. Retain the original documents securely; losing them may impair dispute resolution.
- Deadlines are expressed in Stacks block heights. Account for variable block times when setting deadlines for time-sensitive trades.
- The `reclaim-invoice-advance` function does not return funds on-chain because the advance was already disbursed to the supplier at creation. Off-chain legal agreements between the factor and supplier must govern recourse in that scenario.

---

## License

MIT