;; Liquidity Pool Contract - Automated liquidity provision for peer-to-peer lending
;; Manages pooled funds from multiple lenders for efficient loan matching and yield optimization

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-not-authorized (err u300))
(define-constant err-insufficient-funds (err u301))
(define-constant err-invalid-amount (err u302))
(define-constant err-pool-not-found (err u303))
(define-constant err-withdrawal-too-early (err u304))
(define-constant err-insufficient-liquidity (err u305))

;; Pool configuration constants
(define-constant min-deposit-amount u1000000) ;; 1 STX minimum
(define-constant withdrawal-delay-blocks u1440) ;; ~1 day delay
(define-constant pool-fee-rate u100) ;; 1% pool management fee
(define-constant target-utilization-rate u8000) ;; 80% target utilization

;; Data Variables
(define-data-var next-pool-id uint u1)
(define-data-var total-pools uint u0)
(define-data-var total-tvl uint u0)
(define-data-var protocol-revenue uint u0)

;; Liquidity pool registry
(define-map liquidity-pools
    { pool-id: uint }
    {
        pool-name: (string-utf8 50),
        total-deposits: uint,
        available-liquidity: uint,
        outstanding-loans: uint,
        total-earned: uint,
        pool-apr: uint, ;; Annual Percentage Rate in basis points
        created-block: uint,
        pool-manager: principal,
        min-loan-amount: uint,
        max-loan-amount: uint,
        max-loan-duration: uint,
        risk-level: (string-utf8 20), ;; "low", "medium", "high"
        status: (string-utf8 20) ;; "active", "paused", "closed"
    }
)

;; Liquidity provider positions
(define-map lp-positions
    { pool-id: uint, provider: principal }
    {
        deposit-amount: uint,
        lp-tokens: uint,
        deposit-block: uint,
        earned-yield: uint,
        last-claim-block: uint,
        withdrawal-requested: bool,
        withdrawal-request-block: (optional uint),
        withdrawal-amount: uint
    }
)

;; Pool yield distribution tracking
(define-map yield-distribution
    { pool-id: uint, epoch: uint }
    {
        total-yield: uint,
        yield-per-token: uint,
        distribution-block: uint,
        participants-count: uint,
        total-tokens: uint
    }
)

;; Pool utilization history for APR calculations
(define-map utilization-history
    { pool-id: uint, period: uint }
    {
        utilization-rate: uint, ;; percentage of pool being utilized
        average-loan-duration: uint,
        total-loans-issued: uint,
        pool-performance: uint, ;; 0-100 performance score
        timestamp: uint
    }
)

;; Pool loan allocations
(define-map pool-loans
    { pool-id: uint, loan-id: uint }
    {
        allocated-amount: uint,
        expected-return: uint,
        loan-start-block: uint,
        loan-status: (string-utf8 20), ;; "active", "repaid", "defaulted"
        risk-weight: uint ;; risk weighting for portfolio management
    }
)

;; Automated yield farming strategies
(define-map yield-strategies
    { pool-id: uint, strategy-id: uint }
    {
        strategy-name: (string-utf8 50),
        target-yield: uint,
        risk-parameters: (string-utf8 100),
        allocation-percentage: uint,
        performance-score: uint,
        last-rebalance-block: uint,
        active: bool
    }
)

;; Public Functions

;; Create a new liquidity pool
(define-public (create-liquidity-pool
    (pool-name (string-utf8 50))
    (min-loan-amount uint)
    (max-loan-amount uint)
    (max-loan-duration uint)
    (risk-level (string-utf8 20))
    )
    (let 
        (
            (pool-id (var-get next-pool-id))
            (current-block block-height)
        )
        ;; Create pool
        (map-set liquidity-pools
            { pool-id: pool-id }
            {
                pool-name: pool-name,
                total-deposits: u0,
                available-liquidity: u0,
                outstanding-loans: u0,
                total-earned: u0,
                pool-apr: u800, ;; Starting 8% APR
                created-block: current-block,
                pool-manager: tx-sender,
                min-loan-amount: min-loan-amount,
                max-loan-amount: max-loan-amount,
                max-loan-duration: max-loan-duration,
                risk-level: risk-level,
                status: u"active"
            }
        )
        
        ;; Increment counters
        (var-set next-pool-id (+ pool-id u1))
        (var-set total-pools (+ (var-get total-pools) u1))
        
        (ok pool-id)
    )
)

;; Deposit funds into a liquidity pool
(define-public (deposit-to-pool (pool-id uint) (amount uint))
    (let 
        (
            (pool-info (unwrap! (map-get? liquidity-pools { pool-id: pool-id }) err-pool-not-found))
            (current-block block-height)
            (lp-tokens (calculate-lp-tokens pool-id amount))
            (current-position (default-to 
                {
                    deposit-amount: u0,
                    lp-tokens: u0,
                    deposit-block: current-block,
                    earned-yield: u0,
                    last-claim-block: current-block,
                    withdrawal-requested: false,
                    withdrawal-request-block: none,
                    withdrawal-amount: u0
                }
                (map-get? lp-positions { pool-id: pool-id, provider: tx-sender })
            ))
        )
        ;; Validate deposit amount
        (asserts! (>= amount min-deposit-amount) err-invalid-amount)
        
        ;; Verify pool is active
        (asserts! (is-eq (get status pool-info) u"active") err-not-authorized)
        
        ;; Transfer funds to contract
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        
        ;; Update pool liquidity
        (map-set liquidity-pools
            { pool-id: pool-id }
            (merge pool-info {
                total-deposits: (+ (get total-deposits pool-info) amount),
                available-liquidity: (+ (get available-liquidity pool-info) amount)
            })
        )
        
        ;; Update LP position
        (map-set lp-positions
            { pool-id: pool-id, provider: tx-sender }
            (merge current-position {
                deposit-amount: (+ (get deposit-amount current-position) amount),
                lp-tokens: (+ (get lp-tokens current-position) lp-tokens),
                deposit-block: current-block
            })
        )
        
        ;; Update total TVL
        (var-set total-tvl (+ (var-get total-tvl) amount))
        
        (ok lp-tokens)
    )
)

;; Allocate pool funds to a loan
(define-public (allocate-to-loan (pool-id uint) (loan-id uint) (allocation-amount uint) (expected-return uint))
    (let 
        (
            (pool-info (unwrap! (map-get? liquidity-pools { pool-id: pool-id }) err-pool-not-found))
            (current-block block-height)
        )
        ;; Verify caller is authorized (pool manager or contract owner)
        (asserts! (or (is-eq tx-sender (get pool-manager pool-info)) (is-eq tx-sender contract-owner)) err-not-authorized)
        
        ;; Verify sufficient liquidity
        (asserts! (>= (get available-liquidity pool-info) allocation-amount) err-insufficient-liquidity)
        
        ;; Update pool allocation
        (map-set liquidity-pools
            { pool-id: pool-id }
            (merge pool-info {
                available-liquidity: (- (get available-liquidity pool-info) allocation-amount),
                outstanding-loans: (+ (get outstanding-loans pool-info) allocation-amount)
            })
        )
        
        ;; Record loan allocation
        (map-set pool-loans
            { pool-id: pool-id, loan-id: loan-id }
            {
                allocated-amount: allocation-amount,
                expected-return: expected-return,
                loan-start-block: current-block,
                loan-status: u"active",
                risk-weight: (calculate-risk-weight (get risk-level pool-info))
            }
        )
        
        (ok true)
    )
)

;; Process loan repayment back to pool
(define-public (process-loan-repayment (pool-id uint) (loan-id uint) (repayment-amount uint))
    (let 
        (
            (pool-info (unwrap! (map-get? liquidity-pools { pool-id: pool-id }) err-pool-not-found))
            (loan-allocation (unwrap! (map-get? pool-loans { pool-id: pool-id, loan-id: loan-id }) err-pool-not-found))
            (pool-fee (/ (* repayment-amount pool-fee-rate) u10000))
            (net-repayment (- repayment-amount pool-fee))
        )
        ;; Verify caller is authorized
        (asserts! (or (is-eq tx-sender (get pool-manager pool-info)) (is-eq tx-sender contract-owner)) err-not-authorized)
        
        ;; Update pool with repayment
        (map-set liquidity-pools
            { pool-id: pool-id }
            (merge pool-info {
                available-liquidity: (+ (get available-liquidity pool-info) net-repayment),
                outstanding-loans: (- (get outstanding-loans pool-info) (get allocated-amount loan-allocation)),
                total-earned: (+ (get total-earned pool-info) (- repayment-amount (get allocated-amount loan-allocation)))
            })
        )
        
        ;; Update loan allocation status
        (map-set pool-loans
            { pool-id: pool-id, loan-id: loan-id }
            (merge loan-allocation { loan-status: u"repaid" })
        )
        
        ;; Update protocol revenue
        (var-set protocol-revenue (+ (var-get protocol-revenue) pool-fee))
        
        ;; Trigger yield distribution
        (unwrap-panic (distribute-yield pool-id (- repayment-amount (get allocated-amount loan-allocation))))
        
        (ok true)
    )
)

;; Request withdrawal from pool (with delay)
(define-public (request-withdrawal (pool-id uint) (withdrawal-amount uint))
    (let 
        (
            (pool-info (unwrap! (map-get? liquidity-pools { pool-id: pool-id }) err-pool-not-found))
            (lp-position (unwrap! (map-get? lp-positions { pool-id: pool-id, provider: tx-sender }) err-not-authorized))
            (current-block block-height)
        )
        ;; Verify sufficient balance
        (asserts! (>= (get deposit-amount lp-position) withdrawal-amount) err-insufficient-funds)
        
        ;; Update withdrawal request
        (map-set lp-positions
            { pool-id: pool-id, provider: tx-sender }
            (merge lp-position {
                withdrawal-requested: true,
                withdrawal-request-block: (some current-block),
                withdrawal-amount: withdrawal-amount
            })
        )
        
        (ok true)
    )
)

;; Execute withdrawal after delay period
(define-public (execute-withdrawal (pool-id uint))
    (let 
        (
            (pool-info (unwrap! (map-get? liquidity-pools { pool-id: pool-id }) err-pool-not-found))
            (lp-position (unwrap! (map-get? lp-positions { pool-id: pool-id, provider: tx-sender }) err-not-authorized))
            (current-block block-height)
            (request-block (unwrap! (get withdrawal-request-block lp-position) err-withdrawal-too-early))
            (withdrawal-amount (get withdrawal-amount lp-position))
        )
        ;; Verify withdrawal was requested and delay has passed
        (asserts! (get withdrawal-requested lp-position) err-not-authorized)
        (asserts! (>= (- current-block request-block) withdrawal-delay-blocks) err-withdrawal-too-early)
        
        ;; Verify pool has sufficient liquidity
        (asserts! (>= (get available-liquidity pool-info) withdrawal-amount) err-insufficient-liquidity)
        
        ;; Process withdrawal
        (try! (as-contract (stx-transfer? withdrawal-amount tx-sender tx-sender)))
        
        ;; Update pool liquidity
        (map-set liquidity-pools
            { pool-id: pool-id }
            (merge pool-info {
                total-deposits: (- (get total-deposits pool-info) withdrawal-amount),
                available-liquidity: (- (get available-liquidity pool-info) withdrawal-amount)
            })
        )
        
        ;; Update LP position
        (map-set lp-positions
            { pool-id: pool-id, provider: tx-sender }
            (merge lp-position {
                deposit-amount: (- (get deposit-amount lp-position) withdrawal-amount),
                withdrawal-requested: false,
                withdrawal-request-block: none,
                withdrawal-amount: u0
            })
        )
        
        ;; Update total TVL
        (var-set total-tvl (- (var-get total-tvl) withdrawal-amount))
        
        (ok true)
    )
)

;; Claim accumulated yield
(define-public (claim-yield (pool-id uint))
    (let 
        (
            (lp-position (unwrap! (map-get? lp-positions { pool-id: pool-id, provider: tx-sender }) err-not-authorized))
            (yield-amount (get earned-yield lp-position))
        )
        ;; Verify there is yield to claim
        (asserts! (> yield-amount u0) err-invalid-amount)
        
        ;; Transfer yield to provider
        (try! (as-contract (stx-transfer? yield-amount tx-sender tx-sender)))
        
        ;; Update position
        (map-set lp-positions
            { pool-id: pool-id, provider: tx-sender }
            (merge lp-position {
                earned-yield: u0,
                last-claim-block: block-height
            })
        )
        
        (ok yield-amount)
    )
)

;; Private Functions

;; Calculate LP tokens based on deposit amount
(define-private (calculate-lp-tokens (pool-id uint) (deposit-amount uint))
    (let 
        (
            (pool-info (unwrap-panic (map-get? liquidity-pools { pool-id: pool-id })))
            (total-deposits (get total-deposits pool-info))
        )
        ;; Simplified: 1:1 ratio for now
        ;; In production, would consider pool performance and existing ratios
        deposit-amount
    )
)

;; Calculate risk weight based on pool risk level
(define-private (calculate-risk-weight (risk-level (string-utf8 20)))
    (if (is-eq risk-level u"low")
        u100  ;; 1x weight
        (if (is-eq risk-level u"medium")
            u150  ;; 1.5x weight
            u200  ;; 2x weight for high risk
        )
    )
)

;; Distribute yield to LP token holders
(define-private (distribute-yield (pool-id uint) (yield-amount uint))
    (let 
        (
            (pool-info (unwrap-panic (map-get? liquidity-pools { pool-id: pool-id })))
            (current-block block-height)
        )
        ;; Record yield distribution (simplified - would iterate through all LPs in production)
        (map-set yield-distribution
            { pool-id: pool-id, epoch: current-block }
            {
                total-yield: yield-amount,
                yield-per-token: (/ yield-amount (get total-deposits pool-info)),
                distribution-block: current-block,
                participants-count: u1, ;; Simplified
                total-tokens: (get total-deposits pool-info)
            }
        )
        (ok true)
    )
)

;; Update pool APR based on utilization and performance
(define-private (update-pool-apr (pool-id uint))
    (let 
        (
            (pool-info (unwrap-panic (map-get? liquidity-pools { pool-id: pool-id })))
            (utilization-rate (calculate-utilization-rate pool-id))
            (base-apr u500) ;; 5% base APR
            (utilization-bonus (/ (* utilization-rate u300) u10000)) ;; Up to 3% bonus
        )
        (map-set liquidity-pools
            { pool-id: pool-id }
            (merge pool-info {
                pool-apr: (+ base-apr utilization-bonus)
            })
        )
        (ok true)
    )
)

;; Calculate current pool utilization rate
(define-private (calculate-utilization-rate (pool-id uint))
    (let 
        (
            (pool-info (unwrap-panic (map-get? liquidity-pools { pool-id: pool-id })))
            (total-liquidity (get total-deposits pool-info))
            (outstanding (get outstanding-loans pool-info))
        )
        (if (> total-liquidity u0)
            (/ (* outstanding u10000) total-liquidity)
            u0
        )
    )
)

;; Read-only Functions

;; Get liquidity pool information
(define-read-only (get-liquidity-pool (pool-id uint))
    (map-get? liquidity-pools { pool-id: pool-id })
)

;; Get LP position
(define-read-only (get-lp-position (pool-id uint) (provider principal))
    (map-get? lp-positions { pool-id: pool-id, provider: provider })
)

;; Get pool loan allocation
(define-read-only (get-pool-loan (pool-id uint) (loan-id uint))
    (map-get? pool-loans { pool-id: pool-id, loan-id: loan-id })
)

;; Get yield distribution info
(define-read-only (get-yield-distribution (pool-id uint) (epoch uint))
    (map-get? yield-distribution { pool-id: pool-id, epoch: epoch })
)

;; Get pool utilization rate
(define-read-only (get-pool-utilization (pool-id uint))
    (calculate-utilization-rate pool-id)
)

;; Get platform statistics
(define-read-only (get-platform-stats)
    {
        total-pools: (var-get total-pools),
        total-tvl: (var-get total-tvl),
        protocol-revenue: (var-get protocol-revenue),
        next-pool-id: (var-get next-pool-id)
    }
)

;; Calculate potential yield for a deposit
(define-read-only (calculate-potential-yield (pool-id uint) (deposit-amount uint) (duration-blocks uint))
    (let 
        (
            (pool-info (unwrap! (map-get? liquidity-pools { pool-id: pool-id }) (err u404)))
            (apr (get pool-apr pool-info))
            (annual-blocks u52560) ;; ~365 days worth of blocks
        )
        (ok (/ (* deposit-amount apr duration-blocks) (* annual-blocks u10000)))
    )
)


;; title: liquidity-pool
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

