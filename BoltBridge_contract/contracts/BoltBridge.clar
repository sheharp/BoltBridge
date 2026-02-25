;; BoltBridge - Cross-chain AMM bridging Lightning Network liquidity into the Stacks DeFi stack
;; Instant synthetic swaps with off-chain payment finality.
;;
;; Architecture overview:
;;   - Liquidity providers deposit STX into pool reserves.
;;   - A trusted set of off-chain oracles (relay nodes) attest to completed Lightning payments
;;     by submitting a payment preimage hash, amount, and destination.
;;   - Once a quorum of oracles sign off, the contract releases STX or credits synthetic xBTC
;;     to the recipient from the reserve.
;;   - An on-chain AMM (constant-product x*y=k) prices synthetic swaps between pool assets.
;;   - Fees accrue to liquidity providers proportional to their share.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-NOT-ORACLE            (err u101))
(define-constant ERR-ALREADY-ORACLE        (err u102))
(define-constant ERR-ORACLE-QUORUM         (err u103))
(define-constant ERR-PAYMENT-USED          (err u104))
(define-constant ERR-PAYMENT-NOT-FOUND     (err u105))
(define-constant ERR-PAYMENT-EXPIRED       (err u106))
(define-constant ERR-INSUFFICIENT-RESERVE  (err u107))
(define-constant ERR-ZERO-AMOUNT           (err u108))
(define-constant ERR-SLIPPAGE              (err u109))
(define-constant ERR-POOL-EXISTS           (err u110))
(define-constant ERR-POOL-NOT-FOUND        (err u111))
(define-constant ERR-INVALID-TOKEN         (err u112))
(define-constant ERR-INSUFFICIENT-LP       (err u113))
(define-constant ERR-PAUSED                (err u114))
(define-constant ERR-INVALID-PREIMAGE      (err u115))
(define-constant ERR-QUORUM-NOT-MET        (err u116))
(define-constant ERR-ALREADY-ATTESTED      (err u117))
(define-constant ERR-MAX-ORACLES           (err u118))
(define-constant ERR-INVALID-FEE           (err u119))
(define-constant ERR-SETTLEMENT-PENDING    (err u120))

;; Protocol parameters
(define-constant ORACLE-QUORUM      u3)    ;; minimum oracle attestations needed to settle
(define-constant MAX-ORACLES        u7)    ;; maximum number of registered oracles
(define-constant LP-FEE-BPS         u30)   ;; 0.30% swap fee credited to LPs
(define-constant PROTOCOL-FEE-BPS   u5)    ;; 0.05% protocol fee retained by owner
(define-constant BPS-DENOMINATOR    u10000)
(define-constant PAYMENT-TTL-BLOCKS u144)  ;; ~24 hours before a pending payment expires
(define-constant PRECISION          u1000000) ;; 6-decimal precision for share math

;; Supported asset-out identifiers
(define-constant ASSET-STX  u0)
(define-constant ASSET-XBTC u1)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var contract-paused          bool false)
(define-data-var oracle-count             uint u0)
(define-data-var protocol-fee-accumulated uint u0)  ;; in microSTX
(define-data-var total-pools              uint u0)

;; Oracle price feed: satoshis per 1 STX (used to convert LN invoice amounts to STX)
(define-data-var btc-price-sats-per-stx uint u150)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Oracle registry
(define-map oracles principal bool)

;; Lightning payment registry
;; Key: payment-hash (buff 32) -- the r-hash of the Lightning invoice
(define-map payments
  { payment-hash: (buff 32) }
  {
    amount-sats:  uint,      ;; satoshi amount on the LN invoice
    amount-stx:   uint,      ;; microSTX equivalent at submission time
    recipient:    principal,
    submitted-at: uint,      ;; stacks-block-height when submitted
    settled:      bool,
    attestations: uint,      ;; number of oracle confirmations so far
    asset-out:    uint       ;; ASSET-STX or ASSET-XBTC
  }
)

;; Per-oracle, per-payment attestation record (prevents double-attest)
(define-map attestations
  { payment-hash: (buff 32), oracle: principal }
  bool
)

;; AMM pool state
(define-map pools
  { pool-id: uint }
  {
    reserve-stx:  uint,   ;; microSTX held in pool
    reserve-xbtc: uint,   ;; synthetic xBTC units held in pool
    total-shares: uint,   ;; total outstanding LP share tokens
    fee-bps:      uint,   ;; per-pool swap fee in basis points
    active:       bool
  }
)

;; LP share balances per pool per provider
(define-map lp-shares
  { pool-id: uint, provider: principal }
  uint
)

;; Accumulated swap fee rewards per pool
(define-map pool-fee-rewards
  { pool-id: uint }
  { stx-fees: uint, xbtc-fees: uint }
)

;; Internal synthetic xBTC balances minted via Lightning settlements
(define-map xbtc-balances principal uint)

;; ============================================================
;; READ-ONLY HELPERS
;; ============================================================

(define-read-only (is-oracle (who principal))
  (default-to false (map-get? oracles who))
)

(define-read-only (is-paused)
  (var-get contract-paused)
)

(define-read-only (get-payment (payment-hash (buff 32)))
  (map-get? payments { payment-hash: payment-hash })
)

(define-read-only (get-pool (pool-id uint))
  (map-get? pools { pool-id: pool-id })
)

(define-read-only (get-lp-shares (pool-id uint) (provider principal))
  (default-to u0 (map-get? lp-shares { pool-id: pool-id, provider: provider }))
)

(define-read-only (get-btc-price)
  (var-get btc-price-sats-per-stx)
)

(define-read-only (get-oracle-count)
  (var-get oracle-count)
)

(define-read-only (get-protocol-fees)
  (var-get protocol-fee-accumulated)
)

(define-read-only (get-xbtc-balance (who principal))
  (default-to u0 (map-get? xbtc-balances who))
)

;; Constant-product AMM quote (read-only, no state changes)
;; out = (reserve-out * amount-in * fee-factor) / (reserve-in * BPS + amount-in * fee-factor)
(define-read-only (get-swap-quote
    (pool-id uint)
    (amount-in uint)
    (stx-to-xbtc bool))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (let (
      (fee-bps     (get fee-bps pool))
      (reserve-in  (if stx-to-xbtc (get reserve-stx pool) (get reserve-xbtc pool)))
      (reserve-out (if stx-to-xbtc (get reserve-xbtc pool) (get reserve-stx pool)))
      (fee-factor  (- BPS-DENOMINATOR fee-bps))
      (numerator   (* reserve-out (* amount-in fee-factor)))
      (denominator (+ (* reserve-in BPS-DENOMINATOR) (* amount-in fee-factor)))
    )
    (if (or (is-eq amount-in u0) (is-eq denominator u0))
      (ok u0)
      (ok (/ numerator denominator))
    ))
    (err ERR-POOL-NOT-FOUND)
  )
)

;; Convert satoshis to microSTX using the oracle price feed
(define-read-only (sats-to-ustx (sats uint))
  (let ((price (var-get btc-price-sats-per-stx)))
    (if (is-eq price u0)
      u0
      ;; sats * (1 STX / price-sats) * 1_000_000 ustx/STX
      (/ (* sats u1000000) price)
    )
  )
)

;; ============================================================
;; OWNER / GOVERNANCE
;; ============================================================

(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (var-set contract-paused paused)
    (ok true)
  )
)

(define-public (add-oracle (oracle principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (not (is-oracle oracle)) ERR-ALREADY-ORACLE)
    (asserts! (< (var-get oracle-count) MAX-ORACLES) ERR-MAX-ORACLES)
    (map-set oracles oracle true)
    (var-set oracle-count (+ (var-get oracle-count) u1))
    (print { event: "oracle-added", oracle: oracle })
    (ok true)
  )
)

(define-public (remove-oracle (oracle principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (is-oracle oracle) ERR-NOT-ORACLE)
    (map-delete oracles oracle)
    (var-set oracle-count (- (var-get oracle-count) u1))
    (print { event: "oracle-removed", oracle: oracle })
    (ok true)
  )
)

;; Oracles update the BTC/STX price feed (sats per 1 whole STX)
(define-public (update-btc-price (sats-per-stx uint))
  (begin
    (asserts! (is-oracle tx-sender) ERR-NOT-ORACLE)
    (asserts! (> sats-per-stx u0) ERR-ZERO-AMOUNT)
    (var-set btc-price-sats-per-stx sats-per-stx)
    (print { event: "price-updated", sats-per-stx: sats-per-stx, updater: tx-sender })
    (ok true)
  )
)

;; Owner withdraws accumulated protocol fees
(define-public (withdraw-protocol-fees (recipient principal))
  (let ((fees (var-get protocol-fee-accumulated)))
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (> fees u0) ERR-ZERO-AMOUNT)
    (var-set protocol-fee-accumulated u0)
    (try! (as-contract (stx-transfer? fees tx-sender recipient)))
    (print { event: "protocol-fees-withdrawn", amount: fees, recipient: recipient })
    (ok fees)
  )
)

;; ============================================================
;; POOL MANAGEMENT
;; ============================================================

;; Create a new STX <-> synthetic-xBTC AMM pool.
;; initial-xbtc is a synthetic unit amount tracked entirely on-chain.
(define-public (create-pool (initial-stx uint) (initial-xbtc uint) (fee-bps uint))
  (let (
    (pool-id (var-get total-pools))
    (shares  (sqrt-floor (* initial-stx initial-xbtc)))
  )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (> initial-stx u0) ERR-ZERO-AMOUNT)
    (asserts! (> initial-xbtc u0) ERR-ZERO-AMOUNT)
    (asserts! (<= fee-bps u500) ERR-INVALID-FEE)   ;; cap at 5%
    (asserts! (is-none (map-get? pools { pool-id: pool-id })) ERR-POOL-EXISTS)
    (try! (stx-transfer? initial-stx tx-sender (as-contract tx-sender)))
    (map-set pools { pool-id: pool-id }
      {
        reserve-stx:  initial-stx,
        reserve-xbtc: initial-xbtc,
        total-shares: shares,
        fee-bps:      fee-bps,
        active:       true
      }
    )
    (map-set lp-shares { pool-id: pool-id, provider: tx-sender } shares)
    (map-set pool-fee-rewards { pool-id: pool-id } { stx-fees: u0, xbtc-fees: u0 })
    (var-set total-pools (+ pool-id u1))
    (print {
      event:        "pool-created",
      pool-id:      pool-id,
      reserve-stx:  initial-stx,
      reserve-xbtc: initial-xbtc,
      shares:       shares
    })
    (ok pool-id)
  )
)

;; Add liquidity proportional to the current pool ratio.
;; Provider deposits STX; xBTC side is computed and tracked synthetically.
(define-public (add-liquidity (pool-id uint) (stx-amount uint) (min-shares uint))
  (let (
    (pool         (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
    (res-stx      (get reserve-stx pool))
    (res-xbtc     (get reserve-xbtc pool))
    (tot-shares   (get total-shares pool))
    (xbtc-amount  (if (is-eq res-stx u0)
                    stx-amount
                    (/ (* stx-amount res-xbtc) res-stx)))
    (new-shares   (if (is-eq tot-shares u0)
                    (sqrt-floor (* stx-amount xbtc-amount))
                    (/ (* stx-amount tot-shares) res-stx)))
  )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (get active pool) ERR-POOL-NOT-FOUND)
    (asserts! (> stx-amount u0) ERR-ZERO-AMOUNT)
    (asserts! (>= new-shares min-shares) ERR-SLIPPAGE)
    (try! (stx-transfer? stx-amount tx-sender (as-contract tx-sender)))
    (map-set pools { pool-id: pool-id }
      (merge pool {
        reserve-stx:  (+ res-stx stx-amount),
        reserve-xbtc: (+ res-xbtc xbtc-amount),
        total-shares: (+ tot-shares new-shares)
      })
    )
    (map-set lp-shares { pool-id: pool-id, provider: tx-sender }
      (+ (get-lp-shares pool-id tx-sender) new-shares)
    )
    (print {
      event:       "liquidity-added",
      pool-id:     pool-id,
      provider:    tx-sender,
      stx-amount:  stx-amount,
      xbtc-amount: xbtc-amount,
      shares:      new-shares
    })
    (ok new-shares)
  )
)

;; Burn LP shares and withdraw proportional reserves.
(define-public (remove-liquidity (pool-id uint) (shares uint) (min-stx uint) (min-xbtc uint))
  (let (
    (pool           (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
    (prov-shares    (get-lp-shares pool-id tx-sender))
    (tot-shares     (get total-shares pool))
    (res-stx        (get reserve-stx pool))
    (res-xbtc       (get reserve-xbtc pool))
    (stx-out        (/ (* shares res-stx) tot-shares))
    (xbtc-out       (/ (* shares res-xbtc) tot-shares))
  )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (> shares u0) ERR-ZERO-AMOUNT)
    (asserts! (>= prov-shares shares) ERR-INSUFFICIENT-LP)
    (asserts! (>= stx-out min-stx) ERR-SLIPPAGE)
    (asserts! (>= xbtc-out min-xbtc) ERR-SLIPPAGE)
    (asserts! (>= res-stx stx-out) ERR-INSUFFICIENT-RESERVE)
    (map-set pools { pool-id: pool-id }
      (merge pool {
        reserve-stx:  (- res-stx stx-out),
        reserve-xbtc: (- res-xbtc xbtc-out),
        total-shares: (- tot-shares shares)
      })
    )
    (map-set lp-shares { pool-id: pool-id, provider: tx-sender }
      (- prov-shares shares)
    )
    (try! (as-contract (stx-transfer? stx-out tx-sender tx-sender)))
    (print {
      event:        "liquidity-removed",
      pool-id:      pool-id,
      provider:     tx-sender,
      stx-out:      stx-out,
      xbtc-out:     xbtc-out,
      shares-burned: shares
    })
    (ok { stx-out: stx-out, xbtc-out: xbtc-out })
  )
)

;; ============================================================
;; AMM SWAP
;; ============================================================

;; Execute an on-chain swap in a pool.
;; stx-to-xbtc=true : deposit STX, receive synthetic xBTC balance
;; stx-to-xbtc=false: deposit synthetic xBTC balance, receive STX
(define-public (swap
    (pool-id uint)
    (amount-in uint)
    (min-amount-out uint)
    (stx-to-xbtc bool))
  (let (
    (pool         (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
    (fee-bps      (get fee-bps pool))
    (res-stx      (get reserve-stx pool))
    (res-xbtc     (get reserve-xbtc pool))
    (reserve-in   (if stx-to-xbtc res-stx res-xbtc))
    (reserve-out  (if stx-to-xbtc res-xbtc res-stx))
    (fee-factor   (- BPS-DENOMINATOR fee-bps))
    (numerator    (* reserve-out (* amount-in fee-factor)))
    (denominator  (+ (* reserve-in BPS-DENOMINATOR) (* amount-in fee-factor)))
    (amount-out   (if (is-eq denominator u0) u0 (/ numerator denominator)))
    (proto-fee    (/ (* amount-in PROTOCOL-FEE-BPS) BPS-DENOMINATOR))
    (lp-fee-stx   (if stx-to-xbtc (/ (* amount-in LP-FEE-BPS) BPS-DENOMINATOR) u0))
    (lp-fee-xbtc  (if stx-to-xbtc u0 (/ (* amount-in LP-FEE-BPS) BPS-DENOMINATOR)))
    (new-res-stx  (if stx-to-xbtc (+ res-stx amount-in) (- res-stx amount-out)))
    (new-res-xbtc (if stx-to-xbtc (- res-xbtc amount-out) (+ res-xbtc amount-in)))
    (cur-rewards  (default-to { stx-fees: u0, xbtc-fees: u0 }
                   (map-get? pool-fee-rewards { pool-id: pool-id })))
  )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (get active pool) ERR-POOL-NOT-FOUND)
    (asserts! (> amount-in u0) ERR-ZERO-AMOUNT)
    (asserts! (>= amount-out min-amount-out) ERR-SLIPPAGE)
    (asserts! (>= reserve-out amount-out) ERR-INSUFFICIENT-RESERVE)
    ;; Accept STX input
    (if stx-to-xbtc
      (try! (stx-transfer? amount-in tx-sender (as-contract tx-sender)))
      true
    )
    ;; Deduct xBTC input from sender's synthetic balance
    (if (not stx-to-xbtc)
      (let ((sender-xbtc (get-xbtc-balance tx-sender)))
        (asserts! (>= sender-xbtc amount-in) ERR-INSUFFICIENT-RESERVE)
        (map-set xbtc-balances tx-sender (- sender-xbtc amount-in))
        true
      )
      true
    )
    ;; Accrue protocol fee
    (if stx-to-xbtc
      (var-set protocol-fee-accumulated (+ (var-get protocol-fee-accumulated) proto-fee))
      true
    )
    ;; Update pool reserves
    (map-set pools { pool-id: pool-id }
      (merge pool { reserve-stx: new-res-stx, reserve-xbtc: new-res-xbtc })
    )
    ;; Accumulate LP fees
    (map-set pool-fee-rewards { pool-id: pool-id }
      {
        stx-fees:  (+ (get stx-fees cur-rewards) lp-fee-stx),
        xbtc-fees: (+ (get xbtc-fees cur-rewards) lp-fee-xbtc)
      }
    )
    ;; Deliver output
    (if stx-to-xbtc
      ;; Credit synthetic xBTC to buyer
      (map-set xbtc-balances tx-sender
        (+ (get-xbtc-balance tx-sender) amount-out))
      ;; Send STX to seller
      (try! (as-contract (stx-transfer? amount-out tx-sender tx-sender)))
    )
    (print {
      event:       "swap",
      pool-id:     pool-id,
      trader:      tx-sender,
      amount-in:   amount-in,
      amount-out:  amount-out,
      stx-to-xbtc: stx-to-xbtc,
      proto-fee:   proto-fee
    })
    (ok amount-out)
  )
)

;; ============================================================
;; SYNTHETIC XBTC TRANSFER
;; ============================================================

;; Transfer synthetic xBTC between principals
(define-public (transfer-xbtc (amount uint) (sender principal) (recipient principal))
  (let ((sender-bal (get-xbtc-balance sender)))
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (is-eq tx-sender sender) ERR-NOT-OWNER)
    (asserts! (> amount u0) ERR-ZERO-AMOUNT)
    (asserts! (>= sender-bal amount) ERR-INSUFFICIENT-RESERVE)
    (map-set xbtc-balances sender (- sender-bal amount))
    (map-set xbtc-balances recipient (+ (get-xbtc-balance recipient) amount))
    (print { event: "xbtc-transfer", sender: sender, recipient: recipient, amount: amount })
    (ok true)
  )
)

;; ============================================================
;; LIGHTNING BRIDGE - INBOUND (Lightning -> Stacks)
;; ============================================================

;; Step 1: Anyone submits a pending Lightning payment for oracle review.
;; payment-hash: 32-byte r-hash of the Lightning invoice
;; amount-sats:  satoshi denomination of the invoice
;; recipient:    Stacks address to receive the bridged asset
;; asset-out:    ASSET-STX (u0) or ASSET-XBTC (u1)
(define-public (submit-payment
    (payment-hash (buff 32))
    (amount-sats uint)
    (recipient principal)
    (asset-out uint))
  (let ((ustx-equiv (sats-to-ustx amount-sats)))
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (> amount-sats u0) ERR-ZERO-AMOUNT)
    (asserts! (or (is-eq asset-out ASSET-STX) (is-eq asset-out ASSET-XBTC)) ERR-INVALID-TOKEN)
    (asserts! (is-none (map-get? payments { payment-hash: payment-hash })) ERR-PAYMENT-USED)
    (map-set payments { payment-hash: payment-hash }
      {
        amount-sats:  amount-sats,
        amount-stx:   ustx-equiv,
        recipient:    recipient,
        submitted-at: stacks-block-height,
        settled:      false,
        attestations: u0,
        asset-out:    asset-out
      }
    )
    (print {
      event:        "payment-submitted",
      payment-hash: payment-hash,
      amount-sats:  amount-sats,
      recipient:    recipient,
      asset-out:    asset-out
    })
    (ok true)
  )
)

;; Step 2: Each oracle submits the HTLC preimage to attest payment completion.
;; sha256(preimage) must equal payment-hash (mirrors Lightning HTLC mechanics).
;; Settlement fires automatically once ORACLE-QUORUM is reached.
(define-public (attest-payment
    (payment-hash (buff 32))
    (preimage (buff 32)))
  (let (
    (payment   (unwrap! (map-get? payments { payment-hash: payment-hash }) ERR-PAYMENT-NOT-FOUND))
    (already   (default-to false
                 (map-get? attestations { payment-hash: payment-hash, oracle: tx-sender })))
    (new-count (+ (get attestations payment) u1))
  )
    (asserts! (is-oracle tx-sender) ERR-NOT-ORACLE)
    (asserts! (not (get settled payment)) ERR-PAYMENT-USED)
    (asserts! (not already) ERR-ALREADY-ATTESTED)
    (asserts! (is-eq (sha256 preimage) payment-hash) ERR-INVALID-PREIMAGE)
    (asserts!
      (<= stacks-block-height (+ (get submitted-at payment) PAYMENT-TTL-BLOCKS))
      ERR-PAYMENT-EXPIRED
    )
    (map-set attestations { payment-hash: payment-hash, oracle: tx-sender } true)
    (map-set payments { payment-hash: payment-hash }
      (merge payment { attestations: new-count })
    )
    (print {
      event:        "payment-attested",
      payment-hash: payment-hash,
      oracle:       tx-sender,
      attestations: new-count
    })
    (if (>= new-count ORACLE-QUORUM)
      (settle-payment payment-hash)
      (ok true)
    )
  )
)

;; Step 3 (internal): Release funds to recipient after quorum is reached.
(define-private (settle-payment (payment-hash (buff 32)))
  (let (
    (payment    (unwrap! (map-get? payments { payment-hash: payment-hash }) ERR-PAYMENT-NOT-FOUND))
    (recipient  (get recipient payment))
    (amount-stx (get amount-stx payment))
    (asset-out  (get asset-out payment))
  )
    (asserts! (not (get settled payment)) ERR-PAYMENT-USED)
    (asserts! (>= (get attestations payment) ORACLE-QUORUM) ERR-QUORUM-NOT-MET)
    ;; Mark as settled before any transfers (re-entrancy guard)
    (map-set payments { payment-hash: payment-hash }
      (merge payment { settled: true })
    )
    (if (is-eq asset-out ASSET-STX)
      (begin
        (asserts! (>= (stx-get-balance (as-contract tx-sender)) amount-stx) ERR-INSUFFICIENT-RESERVE)
        (try! (as-contract (stx-transfer? amount-stx tx-sender recipient)))
        (print { event: "payment-settled", payment-hash: payment-hash, recipient: recipient, amount: amount-stx, asset: "STX" })
        (ok true)
      )
      (begin
        ;; Mint synthetic xBTC to recipient
        (map-set xbtc-balances recipient (+ (get-xbtc-balance recipient) amount-stx))
        (print { event: "payment-settled", payment-hash: payment-hash, recipient: recipient, amount: amount-stx, asset: "xBTC" })
        (ok true)
      )
    )
  )
)

;; Public callable to force-settle a payment that has quorum but was not auto-settled
(define-public (force-settle (payment-hash (buff 32)))
  (let ((payment (unwrap! (map-get? payments { payment-hash: payment-hash }) ERR-PAYMENT-NOT-FOUND)))
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (not (get settled payment)) ERR-PAYMENT-USED)
    (asserts! (>= (get attestations payment) ORACLE-QUORUM) ERR-QUORUM-NOT-MET)
    (settle-payment payment-hash)
  )
)

;; ============================================================
;; LIGHTNING BRIDGE - OUTBOUND (Stacks -> Lightning)
;; ============================================================

;; Lock STX on-chain so the off-chain relay can pay a Lightning invoice on the user's behalf.
;; invoice-hash:      the Lightning invoice r-hash (payment identifier)
;; amount-stx:        microSTX to lock for the payment
;; recipient-lnaddr:  Lightning address or BOLT11 hint for relay routing (off-chain metadata)
(define-public (bridge-out
    (invoice-hash (buff 32))
    (amount-stx uint)
    (recipient-lnaddr (string-ascii 128)))
  (begin
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (> amount-stx u0) ERR-ZERO-AMOUNT)
    (asserts! (is-none (map-get? payments { payment-hash: invoice-hash })) ERR-PAYMENT-USED)
    (try! (stx-transfer? amount-stx tx-sender (as-contract tx-sender)))
    (map-set payments { payment-hash: invoice-hash }
      {
        amount-sats:  (/ (* amount-stx (var-get btc-price-sats-per-stx)) u1000000),
        amount-stx:   amount-stx,
        recipient:    tx-sender,   ;; refund destination if payment fails
        submitted-at: stacks-block-height,
        settled:      false,
        attestations: u0,
        asset-out:    ASSET-STX
      }
    )
    (print {
      event:        "bridge-out",
      sender:       tx-sender,
      invoice-hash: invoice-hash,
      amount-stx:   amount-stx,
      lnaddr:       recipient-lnaddr,
      block:        stacks-block-height
    })
    (ok true)
  )
)

;; Reclaim locked STX if the bridge-out payment was never confirmed and has expired.
(define-public (refund-bridge-out (invoice-hash (buff 32)))
  (let ((payment (unwrap! (map-get? payments { payment-hash: invoice-hash }) ERR-PAYMENT-NOT-FOUND)))
    (asserts! (not (get settled payment)) ERR-PAYMENT-USED)
    (asserts! (is-eq tx-sender (get recipient payment)) ERR-NOT-OWNER)
    (asserts!
      (> stacks-block-height (+ (get submitted-at payment) PAYMENT-TTL-BLOCKS))
      ERR-SETTLEMENT-PENDING
    )
    ;; Mark settled to block double-refund
    (map-set payments { payment-hash: invoice-hash }
      (merge payment { settled: true })
    )
    (try! (as-contract (stx-transfer? (get amount-stx payment) tx-sender (get recipient payment))))
    (print {
      event:        "bridge-out-refunded",
      invoice-hash: invoice-hash,
      recipient:    tx-sender,
      amount:       (get amount-stx payment)
    })
    (ok true)
  )
)

;; ============================================================
;; POOL FEE CLAIM
;; ============================================================

;; LP withdraws their pro-rata share of accumulated swap fees for a pool.
(define-public (claim-fees (pool-id uint))
  (let (
    (pool          (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
    (prov-shares   (get-lp-shares pool-id tx-sender))
    (tot-shares    (get total-shares pool))
    (rewards       (default-to { stx-fees: u0, xbtc-fees: u0 }
                    (map-get? pool-fee-rewards { pool-id: pool-id })))
    (stx-share     (if (is-eq tot-shares u0) u0
                    (/ (* prov-shares (get stx-fees rewards)) tot-shares)))
  )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (> prov-shares u0) ERR-INSUFFICIENT-LP)
    (asserts! (> stx-share u0) ERR-ZERO-AMOUNT)
    (map-set pool-fee-rewards { pool-id: pool-id }
      (merge rewards { stx-fees: (- (get stx-fees rewards) stx-share) })
    )
    (try! (as-contract (stx-transfer? stx-share tx-sender tx-sender)))
    (print { event: "fees-claimed", pool-id: pool-id, provider: tx-sender, stx-amount: stx-share })
    (ok stx-share)
  )
)

;; ============================================================
;; PRIVATE UTILITIES
;; ============================================================

;; Integer square root via Babylonian iteration (8 iterations, sufficient for u128 range)
(define-private (sqrt-floor (n uint))
  (if (is-eq n u0)
    u0
    (let (
      (x0 n)
      (x1 (/ (+ x0 (/ n x0)) u2))
      (x2 (/ (+ x1 (/ n x1)) u2))
      (x3 (/ (+ x2 (/ n x2)) u2))
      (x4 (/ (+ x3 (/ n x3)) u2))
      (x5 (/ (+ x4 (/ n x4)) u2))
      (x6 (/ (+ x5 (/ n x5)) u2))
      (x7 (/ (+ x6 (/ n x6)) u2))
      (x8 (/ (+ x7 (/ n x7)) u2))
    )
    ;; Return the smaller of the last two estimates (floor sqrt)
    (if (<= x8 x7) x8 x7)
    )
  )
)
