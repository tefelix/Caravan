;; Caravan - Trade Finance Escrow
;; Purchase order financing, invoice factoring holds, and supplier payment
;; protection for global supply chains.
;;
;; Roles:
;;   buyer        - entity that issues a purchase order and funds escrow
;;   supplier     - entity that fulfills the order and receives payment
;;   factor       - optional third-party that advances funds against an invoice
;;   arbiter      - trusted party that resolves disputes
;;   contract owner - deployer; can register arbiters and set global params
;;
;; Lifecycle (Purchase-Order flow):
;;   1. buyer creates a PO escrow (funds locked)
;;   2. supplier confirms shipment
;;   3. buyer confirms receipt  -> payment released to supplier
;;      OR either party raises dispute -> arbiter decides
;;      OR deadline passes without confirmation -> buyer may reclaim
;;
;; Lifecycle (Invoice-Factoring flow):
;;   1. factor creates an invoice hold (advances funds directly to supplier)
;;   2. buyer pays the invoice face value (net released to factor)
;;      OR deadline passes -> factor marks hold as reclaimed (off-chain recourse)

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-NOT-BUYER             (err u101))
(define-constant ERR-NOT-SUPPLIER          (err u102))
(define-constant ERR-NOT-FACTOR            (err u103))
(define-constant ERR-NOT-ARBITER           (err u104))
(define-constant ERR-NOT-PARTICIPANT       (err u105))
(define-constant ERR-ESCROW-NOT-FOUND      (err u110))
(define-constant ERR-INVOICE-NOT-FOUND     (err u111))
(define-constant ERR-INVALID-AMOUNT        (err u120))
(define-constant ERR-INVALID-DEADLINE      (err u121))
(define-constant ERR-INVALID-STATUS        (err u130))
(define-constant ERR-DEADLINE-NOT-PASSED   (err u131))
(define-constant ERR-DEADLINE-PASSED       (err u132))
(define-constant ERR-ALREADY-REGISTERED    (err u140))
(define-constant ERR-NOT-REGISTERED        (err u141))
(define-constant ERR-PAUSED                (err u160))
(define-constant ERR-FEE-TOO-HIGH          (err u161))

;; Status codes for PO escrows
(define-constant STATUS-PO-FUNDED    u1)
(define-constant STATUS-PO-SHIPPED   u2)
(define-constant STATUS-PO-COMPLETED u3)
(define-constant STATUS-PO-DISPUTED  u4)
(define-constant STATUS-PO-RESOLVED  u5)
(define-constant STATUS-PO-RECLAIMED u6)
(define-constant STATUS-PO-CANCELLED u7)

;; Status codes for invoice holds
(define-constant STATUS-INV-ACTIVE    u1)
(define-constant STATUS-INV-PAID      u2)
(define-constant STATUS-INV-RECLAIMED u3)
(define-constant STATUS-INV-DISPUTED  u4)
(define-constant STATUS-INV-RESOLVED  u5)

;; Fee denominator: basis points (10000 = 100%)
(define-constant FEE-DENOM   u10000)
(define-constant MAX-FEE-BPS u500)   ;; 5% maximum protocol fee

;; ---------------------------------------------------------------------------
;; Data variables
;; ---------------------------------------------------------------------------

(define-data-var contract-paused  bool      false)
(define-data-var protocol-fee-bps uint      u30)   ;; 0.30% default
(define-data-var fee-recipient    principal CONTRACT-OWNER)

(define-data-var next-escrow-id   uint u1)
(define-data-var next-invoice-id  uint u1)

;; ---------------------------------------------------------------------------
;; Data maps
;; ---------------------------------------------------------------------------

;; Registered arbiters
(define-map arbiters principal bool)

;; Purchase-order escrows
(define-map po-escrows
  uint  ;; escrow-id
  {
    buyer:            principal,
    supplier:         principal,
    arbiter:          principal,
    amount:           uint,        ;; microSTX locked in escrow
    description-hash: (buff 32),  ;; SHA-256 of PO document (off-chain)
    deadline:         uint,        ;; stacks block height
    status:           uint,
    created-at:       uint,
    shipped-at:       uint,
    completed-at:     uint,
    dispute-raiser:   (optional principal)
  }
)

;; Invoice factoring holds
(define-map invoice-holds
  uint  ;; invoice-id
  {
    supplier:          principal,
    buyer:             principal,
    factor:            principal,
    face-value:        uint,       ;; full invoice amount (microSTX)
    advance-amount:    uint,       ;; amount factor advanced to supplier
    discount-rate-bps: uint,       ;; factor's yield in basis points
    invoice-hash:      (buff 32),  ;; SHA-256 of invoice document (off-chain)
    deadline:          uint,
    status:            uint,
    created-at:        uint,
    paid-at:           uint,
    dispute-raiser:    (optional principal)
  }
)

;; Counters for off-chain indexing
(define-map buyer-escrow-count    principal uint)
(define-map supplier-invoice-count principal uint)

;; ---------------------------------------------------------------------------
;; Private helpers
;; ---------------------------------------------------------------------------

(define-private (is-paused)
  (var-get contract-paused)
)

(define-private (is-arbiter (who principal))
  (default-to false (map-get? arbiters who))
)

(define-private (calc-fee (amount uint))
  (/ (* amount (var-get protocol-fee-bps)) FEE-DENOM)
)

;; ---------------------------------------------------------------------------
;; Admin functions
;; ---------------------------------------------------------------------------

(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (ok (var-set contract-paused paused))
  )
)

(define-public (set-protocol-fee (fee-bps uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (<= fee-bps MAX-FEE-BPS) ERR-FEE-TOO-HIGH)
    (ok (var-set protocol-fee-bps fee-bps))
  )
)

(define-public (set-fee-recipient (recipient principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (ok (var-set fee-recipient recipient))
  )
)

(define-public (register-arbiter (arbiter principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (not (is-arbiter arbiter)) ERR-ALREADY-REGISTERED)
    (ok (map-set arbiters arbiter true))
  )
)

(define-public (revoke-arbiter (arbiter principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (is-arbiter arbiter) ERR-NOT-REGISTERED)
    (ok (map-delete arbiters arbiter))
  )
)

;; ---------------------------------------------------------------------------
;; Purchase-Order Escrow - public functions
;; ---------------------------------------------------------------------------

;; Buyer creates a PO escrow by locking STX.
;;   amount           - microSTX to lock (protocol fee deducted on release)
;;   supplier         - expected fulfilling party
;;   arbiter          - registered arbiter for dispute resolution
;;   deadline         - stacks block height after which buyer may reclaim
;;   description-hash - SHA-256 hash of the purchase order document
(define-public (create-po-escrow
    (amount           uint)
    (supplier         principal)
    (arbiter          principal)
    (deadline         uint)
    (description-hash (buff 32))
  )
  (let
    (
      (escrow-id (var-get next-escrow-id))
      (buyer     tx-sender)
    )
    (asserts! (not (is-paused)) ERR-PAUSED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (asserts! (> deadline stacks-block-height) ERR-INVALID-DEADLINE)
    (asserts! (is-arbiter arbiter) ERR-NOT-REGISTERED)
    ;; Lock buyer funds in contract
    (try! (stx-transfer? amount buyer (as-contract tx-sender)))
    (map-set po-escrows escrow-id
      {
        buyer:            buyer,
        supplier:         supplier,
        arbiter:          arbiter,
        amount:           amount,
        description-hash: description-hash,
        deadline:         deadline,
        status:           STATUS-PO-FUNDED,
        created-at:       stacks-block-height,
        shipped-at:       u0,
        completed-at:     u0,
        dispute-raiser:   none
      }
    )
    (var-set next-escrow-id (+ escrow-id u1))
    (map-set buyer-escrow-count buyer
      (+ (default-to u0 (map-get? buyer-escrow-count buyer)) u1)
    )
    (print {event: "po-escrow-created", escrow-id: escrow-id,
            buyer: buyer, supplier: supplier,
            amount: amount, deadline: deadline})
    (ok escrow-id)
  )
)

;; Supplier marks goods as shipped, advancing escrow to SHIPPED status.
(define-public (confirm-shipment (escrow-id uint))
  (let
    (
      (escrow (unwrap! (map-get? po-escrows escrow-id) ERR-ESCROW-NOT-FOUND))
    )
    (asserts! (not (is-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender (get supplier escrow)) ERR-NOT-SUPPLIER)
    (asserts! (is-eq (get status escrow) STATUS-PO-FUNDED) ERR-INVALID-STATUS)
    (asserts! (<= stacks-block-height (get deadline escrow)) ERR-DEADLINE-PASSED)
    (map-set po-escrows escrow-id
      (merge escrow {status: STATUS-PO-SHIPPED, shipped-at: stacks-block-height})
    )
    (print {event: "shipment-confirmed", escrow-id: escrow-id,
            supplier: tx-sender, block: stacks-block-height})
    (ok true)
  )
)

;; Buyer confirms receipt of goods. Releases payment to supplier (minus fee).
(define-public (confirm-receipt (escrow-id uint))
  (let
    (
      (escrow   (unwrap! (map-get? po-escrows escrow-id) ERR-ESCROW-NOT-FOUND))
      (amount   (get amount escrow))
      (fee      (calc-fee amount))
      (payout   (- amount fee))
      (supplier (get supplier escrow))
    )
    (asserts! (not (is-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender (get buyer escrow)) ERR-NOT-BUYER)
    (asserts! (is-eq (get status escrow) STATUS-PO-SHIPPED) ERR-INVALID-STATUS)
    (try! (as-contract (stx-transfer? payout tx-sender supplier)))
    (if (> fee u0)
      (try! (as-contract (stx-transfer? fee tx-sender (var-get fee-recipient))))
      true
    )
    (map-set po-escrows escrow-id
      (merge escrow {status: STATUS-PO-COMPLETED, completed-at: stacks-block-height})
    )
    (print {event: "po-completed", escrow-id: escrow-id,
            supplier: supplier, payout: payout, fee: fee})
    (ok true)
  )
)

;; Buyer or supplier raises a dispute. Moves escrow to DISPUTED status.
(define-public (raise-po-dispute (escrow-id uint))
  (let
    (
      (escrow (unwrap! (map-get? po-escrows escrow-id) ERR-ESCROW-NOT-FOUND))
      (caller tx-sender)
    )
    (asserts! (not (is-paused)) ERR-PAUSED)
    (asserts!
      (or (is-eq caller (get buyer escrow))
          (is-eq caller (get supplier escrow)))
      ERR-NOT-PARTICIPANT
    )
    (asserts!
      (or (is-eq (get status escrow) STATUS-PO-FUNDED)
          (is-eq (get status escrow) STATUS-PO-SHIPPED))
      ERR-INVALID-STATUS
    )
    (map-set po-escrows escrow-id
      (merge escrow {status: STATUS-PO-DISPUTED, dispute-raiser: (some caller)})
    )
    (print {event: "po-dispute-raised", escrow-id: escrow-id, raiser: caller})
    (ok true)
  )
)

;; Arbiter resolves a disputed PO escrow.
;;   release-to-supplier true  -> funds go to supplier (minus protocol fee)
;;   release-to-supplier false -> funds returned to buyer (minus protocol fee)
(define-public (resolve-po-dispute (escrow-id uint) (release-to-supplier bool))
  (let
    (
      (escrow    (unwrap! (map-get? po-escrows escrow-id) ERR-ESCROW-NOT-FOUND))
      (amount    (get amount escrow))
      (fee       (calc-fee amount))
      (payout    (- amount fee))
      (supplier  (get supplier escrow))
      (buyer     (get buyer escrow))
      (recipient (if release-to-supplier supplier buyer))
    )
    (asserts! (not (is-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender (get arbiter escrow)) ERR-NOT-ARBITER)
    (asserts! (is-eq (get status escrow) STATUS-PO-DISPUTED) ERR-INVALID-STATUS)
    (try! (as-contract (stx-transfer? payout tx-sender recipient)))
    (if (> fee u0)
      (try! (as-contract (stx-transfer? fee tx-sender (var-get fee-recipient))))
      true
    )
    (map-set po-escrows escrow-id
      (merge escrow {status: STATUS-PO-RESOLVED, completed-at: stacks-block-height})
    )
    (print {event: "po-dispute-resolved", escrow-id: escrow-id,
            release-to-supplier: release-to-supplier,
            recipient: recipient, payout: payout, fee: fee})
    (ok true)
  )
)

;; Buyer reclaims escrowed funds after the deadline if the supplier never shipped.
(define-public (reclaim-po-escrow (escrow-id uint))
  (let
    (
      (escrow (unwrap! (map-get? po-escrows escrow-id) ERR-ESCROW-NOT-FOUND))
      (amount (get amount escrow))
      (buyer  (get buyer escrow))
    )
    (asserts! (not (is-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender buyer) ERR-NOT-BUYER)
    (asserts! (is-eq (get status escrow) STATUS-PO-FUNDED) ERR-INVALID-STATUS)
    (asserts! (> stacks-block-height (get deadline escrow)) ERR-DEADLINE-NOT-PASSED)
    (try! (as-contract (stx-transfer? amount tx-sender buyer)))
    (map-set po-escrows escrow-id
      (merge escrow {status: STATUS-PO-RECLAIMED})
    )
    (print {event: "po-reclaimed", escrow-id: escrow-id,
            buyer: buyer, amount: amount})
    (ok true)
  )
)

;; Buyer cancels a funded escrow before the supplier ships.
;; No protocol fee is charged on cancellation.
(define-public (cancel-po-escrow (escrow-id uint))
  (let
    (
      (escrow (unwrap! (map-get? po-escrows escrow-id) ERR-ESCROW-NOT-FOUND))
      (amount (get amount escrow))
      (buyer  (get buyer escrow))
    )
    (asserts! (not (is-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender buyer) ERR-NOT-BUYER)
    (asserts! (is-eq (get status escrow) STATUS-PO-FUNDED) ERR-INVALID-STATUS)
    (try! (as-contract (stx-transfer? amount tx-sender buyer)))
    (map-set po-escrows escrow-id
      (merge escrow {status: STATUS-PO-CANCELLED})
    )
    (print {event: "po-cancelled", escrow-id: escrow-id,
            buyer: buyer, amount: amount})
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Invoice Factoring Hold - public functions
;; ---------------------------------------------------------------------------

;; A factor advances funds (advance-amount) directly to the supplier against
;; a receivable. The buyer later pays the face-value to settle the invoice.
;;
;;   supplier           - party that delivered goods/services
;;   buyer              - obligor on the invoice
;;   face-value         - total amount the buyer owes (microSTX)
;;   advance-amount     - amount the factor advances now (<= face-value)
;;   discount-rate-bps  - factor's effective yield (informational, basis pts)
;;   deadline           - stacks block height by which buyer must pay
;;   invoice-hash       - SHA-256 hash of the invoice document (off-chain)
(define-public (create-invoice-hold
    (supplier           principal)
    (buyer              principal)
    (face-value         uint)
    (advance-amount     uint)
    (discount-rate-bps  uint)
    (deadline           uint)
    (invoice-hash       (buff 32))
  )
  (let
    (
      (invoice-id (var-get next-invoice-id))
      (factor     tx-sender)
    )
    (asserts! (not (is-paused)) ERR-PAUSED)
    (asserts! (> advance-amount u0) ERR-INVALID-AMOUNT)
    (asserts! (>= face-value advance-amount) ERR-INVALID-AMOUNT)
    (asserts! (> deadline stacks-block-height) ERR-INVALID-DEADLINE)
    (asserts! (< discount-rate-bps FEE-DENOM) ERR-FEE-TOO-HIGH)
    ;; Factor locks advance amount into contract
    (try! (stx-transfer? advance-amount factor (as-contract tx-sender)))
    (map-set invoice-holds invoice-id
      {
        supplier:          supplier,
        buyer:             buyer,
        factor:            factor,
        face-value:        face-value,
        advance-amount:    advance-amount,
        discount-rate-bps: discount-rate-bps,
        invoice-hash:      invoice-hash,
        deadline:          deadline,
        status:            STATUS-INV-ACTIVE,
        created-at:        stacks-block-height,
        paid-at:           u0,
        dispute-raiser:    none
      }
    )
    ;; Immediately pay the advance to the supplier
    (try! (as-contract (stx-transfer? advance-amount tx-sender supplier)))
    (var-set next-invoice-id (+ invoice-id u1))
    (map-set supplier-invoice-count supplier
      (+ (default-to u0 (map-get? supplier-invoice-count supplier)) u1)
    )
    (print {event: "invoice-hold-created", invoice-id: invoice-id,
            factor: factor, supplier: supplier, buyer: buyer,
            face-value: face-value, advance-amount: advance-amount,
            deadline: deadline})
    (ok invoice-id)
  )
)

;; Buyer pays the invoice face-value. Net amount (minus protocol fee)
;; is released to the factor.
(define-public (pay-invoice (invoice-id uint))
  (let
    (
      (inv      (unwrap! (map-get? invoice-holds invoice-id) ERR-INVOICE-NOT-FOUND))
      (face-val (get face-value inv))
      (fee      (calc-fee face-val))
      (net      (- face-val fee))
      (factor   (get factor inv))
      (buyer    (get buyer inv))
    )
    (asserts! (not (is-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender buyer) ERR-NOT-BUYER)
    (asserts! (is-eq (get status inv) STATUS-INV-ACTIVE) ERR-INVALID-STATUS)
    (asserts! (<= stacks-block-height (get deadline inv)) ERR-DEADLINE-PASSED)
    ;; Buyer sends face-value to contract
    (try! (stx-transfer? face-val buyer (as-contract tx-sender)))
    ;; Release net proceeds to factor
    (try! (as-contract (stx-transfer? net tx-sender factor)))
    ;; Collect protocol fee
    (if (> fee u0)
      (try! (as-contract (stx-transfer? fee tx-sender (var-get fee-recipient))))
      true
    )
    (map-set invoice-holds invoice-id
      (merge inv {status: STATUS-INV-PAID, paid-at: stacks-block-height})
    )
    (print {event: "invoice-paid", invoice-id: invoice-id,
            buyer: buyer, factor: factor,
            face-value: face-val, net: net, fee: fee})
    (ok true)
  )
)

;; Factor marks an overdue invoice as reclaimed after the deadline passes.
;; The advance was already paid out to the supplier at creation time, so no
;; on-chain funds are returned here. This state change supports off-chain
;; legal and credit recourse tracking.
(define-public (reclaim-invoice-advance (invoice-id uint))
  (let
    (
      (inv    (unwrap! (map-get? invoice-holds invoice-id) ERR-INVOICE-NOT-FOUND))
      (factor (get factor inv))
    )
    (asserts! (not (is-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender factor) ERR-NOT-FACTOR)
    (asserts! (is-eq (get status inv) STATUS-INV-ACTIVE) ERR-INVALID-STATUS)
    (asserts! (> stacks-block-height (get deadline inv)) ERR-DEADLINE-NOT-PASSED)
    (map-set invoice-holds invoice-id
      (merge inv {status: STATUS-INV-RECLAIMED})
    )
    (print {event: "invoice-reclaimed", invoice-id: invoice-id,
            factor: factor, buyer: (get buyer inv),
            advance: (get advance-amount inv)})
    (ok true)
  )
)

;; Any participant (buyer, supplier, or factor) may raise a dispute on an
;; active invoice hold, pausing further state transitions.
(define-public (raise-invoice-dispute (invoice-id uint))
  (let
    (
      (inv    (unwrap! (map-get? invoice-holds invoice-id) ERR-INVOICE-NOT-FOUND))
      (caller tx-sender)
    )
    (asserts! (not (is-paused)) ERR-PAUSED)
    (asserts!
      (or (is-eq caller (get buyer inv))
          (is-eq caller (get factor inv))
          (is-eq caller (get supplier inv)))
      ERR-NOT-PARTICIPANT
    )
    (asserts! (is-eq (get status inv) STATUS-INV-ACTIVE) ERR-INVALID-STATUS)
    (map-set invoice-holds invoice-id
      (merge inv {status: STATUS-INV-DISPUTED, dispute-raiser: (some caller)})
    )
    (print {event: "invoice-dispute-raised", invoice-id: invoice-id,
            raiser: caller})
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Read-only functions
;; ---------------------------------------------------------------------------

(define-read-only (get-po-escrow (escrow-id uint))
  (map-get? po-escrows escrow-id)
)

(define-read-only (get-invoice-hold (invoice-id uint))
  (map-get? invoice-holds invoice-id)
)

(define-read-only (get-next-escrow-id)
  (var-get next-escrow-id)
)

(define-read-only (get-next-invoice-id)
  (var-get next-invoice-id)
)

(define-read-only (get-protocol-fee-bps)
  (var-get protocol-fee-bps)
)

(define-read-only (get-fee-recipient)
  (var-get fee-recipient)
)

(define-read-only (get-is-paused)
  (var-get contract-paused)
)

(define-read-only (get-is-arbiter (who principal))
  (is-arbiter who)
)

(define-read-only (get-buyer-escrow-count (buyer principal))
  (default-to u0 (map-get? buyer-escrow-count buyer))
)

(define-read-only (get-supplier-invoice-count (supplier principal))
  (default-to u0 (map-get? supplier-invoice-count supplier))
)

;; Compute the expected protocol fee for a given gross amount.
(define-read-only (quote-fee (amount uint))
  (calc-fee amount)
)

;; Returns true if the PO escrow deadline has passed.
(define-read-only (is-po-deadline-passed (escrow-id uint))
  (match (map-get? po-escrows escrow-id)
    escrow (> stacks-block-height (get deadline escrow))
    false
  )
)

;; Returns true if the invoice hold deadline has passed.
(define-read-only (is-invoice-deadline-passed (invoice-id uint))
  (match (map-get? invoice-holds invoice-id)
    inv (> stacks-block-height (get deadline inv))
    false
  )
)
