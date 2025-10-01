;; Peer-to-Peer Lending Platform - Loan Matcher Contract
;; Matches lenders with borrowers, manages collateral requirements, automates interest payments,
;; handles liquidations, and maintains credit risk assessments

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-authorized (err u101))
(define-constant err-insufficient-collateral (err u102))
(define-constant err-loan-not-found (err u103))
(define-constant err-invalid-amount (err u104))
(define-constant err-loan-already-active (err u105))
(define-constant err-loan-not-active (err u106))
(define-constant err-insufficient-funds (err u107))
(define-constant err-liquidation-not-required (err u108))
(define-constant err-payment-failed (err u109))

;; Configuration constants
(define-constant min-collateral-ratio u120) ;; 120% minimum collateral ratio
(define-constant liquidation-threshold u110) ;; 110% liquidation threshold
(define-constant max-annual-interest-rate u2000) ;; 20% max annual interest rate (in basis points)
(define-constant platform-fee-rate u50) ;; 0.5% platform fee (in basis points)

;; Data Variables
(define-data-var next-loan-id uint u1)
(define-data-var next-lender-id uint u1)
(define-data-var total-loans uint u0)
(define-data-var total-active-loans uint u0)
(define-data-var total-volume uint u0)
(define-data-var protocol-treasury uint u0)

;; Data Maps

;; Lender registry with lending preferences and statistics
(define-map lenders
    { lender-id: uint }
    {
        lender-principal: principal,
        total-lent: uint,
        available-funds: uint,
        earned-interest: uint,
        active-loans: uint,
        preferred-min-rate: uint, ;; in basis points
        preferred-max-duration: uint, ;; in days
        risk-tolerance: (string-utf8 20), ;; "low", "medium", "high"
        registration-date: uint,
        reputation-score: uint ;; 0-1000 score
    }
)

;; Loan registry with comprehensive loan details
(define-map loans
    { loan-id: uint }
    {
        borrower: principal,
        lender-id: uint,
        principal-amount: uint,
        collateral-amount: uint,
        collateral-type: (string-utf8 10), ;; "STX", "BTC", etc.
        interest-rate: uint, ;; annual rate in basis points
        duration-days: uint,
        start-block: uint,
        end-block: uint,
        status: (string-utf8 20), ;; "pending", "active", "repaid", "liquidated", "defaulted"
        total-repaid: uint,
        last-payment-block: uint,
        collateral-ratio: uint, ;; current collateral ratio
        liquidation-price: uint, ;; price at which liquidation triggers
        created-at: uint
    }
)

;; Borrower credit profiles and history
(define-map borrower-profiles
    { borrower: principal }
    {
        total-borrowed: uint,
        total-repaid: uint,
        active-loans-count: uint,
        completed-loans: uint,
        defaulted-loans: uint,
        credit-score: uint, ;; 300-850 range
        last-loan-date: uint,
        average-repayment-time: uint,
        total-collateral-posted: uint
    }
)

;; Interest payment tracking for automated distributions
(define-map payment-schedule
    { loan-id: uint, payment-number: uint }
    {
        due-amount: uint,
        due-block: uint,
        paid-amount: uint,
        paid-block: (optional uint),
        interest-portion: uint,
        principal-portion: uint,
        late-fee: uint,
        status: (string-utf8 20) ;; "pending", "paid", "overdue"
    }
)

;; Collateral tracking and valuation
(define-map collateral-positions
    { loan-id: uint }
    {
        asset-type: (string-utf8 10),
        locked-amount: uint,
        current-value: uint,
        lock-block: uint,
        unlock-conditions: (string-utf8 50),
        liquidation-bonus: uint, ;; bonus percentage for liquidators
        last-valuation-block: uint
    }
)

;; Liquidation records for transparency
(define-map liquidations
    { loan-id: uint }
    {
        liquidator: principal,
        liquidation-block: uint,
        collateral-sold: uint,
        repayment-amount: uint,
        liquidation-bonus: uint,
        remaining-collateral: uint,
        trigger-ratio: uint
    }
)

;; Interest rate model parameters
(define-map interest-rate-model
    { model-version: uint }
    {
        base-rate: uint, ;; base annual rate in basis points
        multiplier: uint, ;; rate multiplier based on utilization
        jump-multiplier: uint, ;; high utilization multiplier
        optimal-utilization: uint, ;; optimal pool utilization percentage
        reserve-factor: uint ;; percentage of interest for reserves
    }
)

;; Platform statistics and metrics
(define-map platform-stats
    { stat-type: (string-utf8 20) }
    {
        value: uint,
        last-updated: uint
    }
)

;; Public Functions

;; Register as a lender with lending preferences
(define-public (register-lender
    (preferred-min-rate uint)
    (preferred-max-duration uint)
    (risk-tolerance (string-utf8 20))
    )
    (let 
        (
            (lender-id (var-get next-lender-id))
            (current-block block-height)
        )
        ;; Store lender information
        (map-set lenders
            { lender-id: lender-id }
            {
                lender-principal: tx-sender,
                total-lent: u0,
                available-funds: u0,
                earned-interest: u0,
                active-loans: u0,
                preferred-min-rate: preferred-min-rate,
                preferred-max-duration: preferred-max-duration,
                risk-tolerance: risk-tolerance,
                registration-date: current-block,
                reputation-score: u500 ;; Starting reputation
            }
        )
        
        ;; Increment next lender ID
        (var-set next-lender-id (+ lender-id u1))
        
        (ok lender-id)
    )
)

;; Deposit funds to lending pool
(define-public (deposit-funds (lender-id uint) (amount uint))
    (let 
        (
            (lender-info (unwrap! (map-get? lenders { lender-id: lender-id }) err-not-authorized))
        )
        ;; Verify caller is the lender
        (asserts! (is-eq tx-sender (get lender-principal lender-info)) err-not-authorized)
        
        ;; Transfer STX to contract
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        
        ;; Update lender available funds
        (map-set lenders
            { lender-id: lender-id }
            (merge lender-info {
                available-funds: (+ (get available-funds lender-info) amount)
            })
        )
        
        (ok true)
    )
)

;; Request a loan with collateral
(define-public (request-loan
    (principal-amount uint)
    (collateral-amount uint)
    (collateral-type (string-utf8 10))
    (max-interest-rate uint)
    (duration-days uint)
    )
    (let 
        (
            (loan-id (var-get next-loan-id))
            (current-block block-height)
            (collateral-ratio (calculate-collateral-ratio principal-amount collateral-amount))
        )
        ;; Validate collateral ratio
        (asserts! (>= collateral-ratio min-collateral-ratio) err-insufficient-collateral)
        
        ;; Validate loan parameters
        (asserts! (> principal-amount u0) err-invalid-amount)
        (asserts! (<= max-interest-rate max-annual-interest-rate) err-invalid-amount)
        
        ;; Lock collateral (transfer to contract)
        (try! (stx-transfer? collateral-amount tx-sender (as-contract tx-sender)))
        
        ;; Create loan record
        (map-set loans
            { loan-id: loan-id }
            {
                borrower: tx-sender,
                lender-id: u0, ;; To be assigned when matched
                principal-amount: principal-amount,
                collateral-amount: collateral-amount,
                collateral-type: collateral-type,
                interest-rate: u0, ;; To be set when matched
                duration-days: duration-days,
                start-block: u0,
                end-block: u0,
                status: u"pending",
                total-repaid: u0,
                last-payment-block: u0,
                collateral-ratio: collateral-ratio,
                liquidation-price: (calculate-liquidation-price principal-amount collateral-amount),
                created-at: current-block
            }
        )
        
        ;; Store collateral position
        (map-set collateral-positions
            { loan-id: loan-id }
            {
                asset-type: collateral-type,
                locked-amount: collateral-amount,
                current-value: collateral-amount, ;; Simplified - would use oracle in production
                lock-block: current-block,
                unlock-conditions: u"loan_repayment_or_liquidation",
                liquidation-bonus: u500, ;; 5% liquidation bonus
                last-valuation-block: current-block
            }
        )
        
        ;; Update borrower profile
        (unwrap-panic (update-borrower-profile tx-sender principal-amount))
        
        ;; Increment counters
        (var-set next-loan-id (+ loan-id u1))
        (var-set total-loans (+ (var-get total-loans) u1))
        
        (ok loan-id)
    )
)

;; Match a loan with a lender
(define-public (match-loan (loan-id uint) (lender-id uint) (agreed-interest-rate uint))
    (let 
        (
            (loan-info (unwrap! (map-get? loans { loan-id: loan-id }) err-loan-not-found))
            (lender-info (unwrap! (map-get? lenders { lender-id: lender-id }) err-not-authorized))
            (current-block block-height)
            (loan-end-block (+ current-block (* (get duration-days loan-info) u144))) ;; ~144 blocks per day
        )
        ;; Verify loan is pending
        (asserts! (is-eq (get status loan-info) u"pending") err-loan-already-active)
        
        ;; Verify lender has sufficient funds
        (asserts! (>= (get available-funds lender-info) (get principal-amount loan-info)) err-insufficient-funds)
        
        ;; Verify caller is authorized (lender or contract owner)
        (asserts! (or (is-eq tx-sender (get lender-principal lender-info)) (is-eq tx-sender contract-owner)) err-not-authorized)
        
        ;; Transfer loan amount to borrower
        (try! (as-contract (stx-transfer? (get principal-amount loan-info) tx-sender (get borrower loan-info))))
        
        ;; Update loan with lender and active status
        (map-set loans
            { loan-id: loan-id }
            (merge loan-info {
                lender-id: lender-id,
                interest-rate: agreed-interest-rate,
                start-block: current-block,
                end-block: loan-end-block,
                status: u"active"
            })
        )
        
        ;; Update lender funds and active loans
        (map-set lenders
            { lender-id: lender-id }
            (merge lender-info {
                available-funds: (- (get available-funds lender-info) (get principal-amount loan-info)),
                total-lent: (+ (get total-lent lender-info) (get principal-amount loan-info)),
                active-loans: (+ (get active-loans lender-info) u1)
            })
        )
        
        ;; Create payment schedule
        (unwrap-panic (create-payment-schedule loan-id (get principal-amount loan-info) agreed-interest-rate (get duration-days loan-info)))
        
        ;; Update counters
        (var-set total-active-loans (+ (var-get total-active-loans) u1))
        (var-set total-volume (+ (var-get total-volume) (get principal-amount loan-info)))
        
        (ok true)
    )
)

;; Make a loan payment
(define-public (make-payment (loan-id uint) (payment-amount uint))
    (let 
        (
            (loan-info (unwrap! (map-get? loans { loan-id: loan-id }) err-loan-not-found))
            (lender-info (unwrap! (map-get? lenders { lender-id: (get lender-id loan-info) }) err-not-authorized))
            (current-block block-height)
            (platform-fee (/ (* payment-amount platform-fee-rate) u10000))
            (net-payment (- payment-amount platform-fee))
        )
        ;; Verify caller is borrower
        (asserts! (is-eq tx-sender (get borrower loan-info)) err-not-authorized)
        
        ;; Verify loan is active
        (asserts! (is-eq (get status loan-info) u"active") err-loan-not-active)
        
        ;; Transfer payment from borrower
        (try! (stx-transfer? payment-amount tx-sender (as-contract tx-sender)))
        
        ;; Transfer net payment to lender
        (try! (as-contract (stx-transfer? net-payment tx-sender (get lender-principal lender-info))))
        
        ;; Update protocol treasury with fee
        (var-set protocol-treasury (+ (var-get protocol-treasury) platform-fee))
        
        ;; Update loan payment record
        (map-set loans
            { loan-id: loan-id }
            (merge loan-info {
                total-repaid: (+ (get total-repaid loan-info) payment-amount),
                last-payment-block: current-block
            })
        )
        
        ;; Update lender earned interest
        (map-set lenders
            { lender-id: (get lender-id loan-info) }
            (merge lender-info {
                earned-interest: (+ (get earned-interest lender-info) net-payment)
            })
        )
        
        ;; Check if loan is fully repaid
        (let ((total-due (calculate-total-due loan-id)))
            (if (>= (+ (get total-repaid loan-info) payment-amount) total-due)
                (complete-loan-repayment loan-id)
                (ok true)
            )
        )
    )
)

;; Liquidate an undercollateralized loan
(define-public (liquidate-loan (loan-id uint))
    (let 
        (
            (loan-info (unwrap! (map-get? loans { loan-id: loan-id }) err-loan-not-found))
            (collateral-info (unwrap! (map-get? collateral-positions { loan-id: loan-id }) err-loan-not-found))
            (current-ratio (get collateral-ratio loan-info))
            (current-block block-height)
        )
        ;; Verify loan is active
        (asserts! (is-eq (get status loan-info) u"active") err-loan-not-active)
        
        ;; Verify liquidation is required
        (asserts! (<= current-ratio liquidation-threshold) err-liquidation-not-required)
        
        ;; Calculate liquidation amounts
        (let 
            (
                (outstanding-debt (calculate-outstanding-debt loan-id))
                (liquidation-bonus (/ (* (get locked-amount collateral-info) (get liquidation-bonus collateral-info)) u10000))
                (liquidator-reward (+ outstanding-debt liquidation-bonus))
                (remaining-collateral (- (get locked-amount collateral-info) liquidator-reward))
            )
            
            ;; Transfer collateral to liquidator
            (try! (as-contract (stx-transfer? liquidator-reward tx-sender tx-sender)))
            
            ;; Return remaining collateral to borrower (if any)
            (unwrap-panic (if (> remaining-collateral u0)
                (as-contract (stx-transfer? remaining-collateral tx-sender (get borrower loan-info)))
                (ok true)
            ))
            
            ;; Update loan status
            (map-set loans
                { loan-id: loan-id }
                (merge loan-info { status: u"liquidated" })
            )
            
            ;; Record liquidation
            (map-set liquidations
                { loan-id: loan-id }
                {
                    liquidator: tx-sender,
                    liquidation-block: current-block,
                    collateral-sold: liquidator-reward,
                    repayment-amount: outstanding-debt,
                    liquidation-bonus: liquidation-bonus,
                    remaining-collateral: remaining-collateral,
                    trigger-ratio: current-ratio
                }
            )
            
            ;; Update counters
            (var-set total-active-loans (- (var-get total-active-loans) u1))
            
            (ok true)
        )
    )
)

;; Private Functions

;; Calculate collateral ratio (collateral value / loan amount * 100)
(define-private (calculate-collateral-ratio (loan-amount uint) (collateral-amount uint))
    (/ (* collateral-amount u100) loan-amount)
)

;; Calculate liquidation price threshold
(define-private (calculate-liquidation-price (loan-amount uint) (collateral-amount uint))
    (/ (* loan-amount liquidation-threshold) u100)
)

;; Update borrower credit profile
(define-private (update-borrower-profile (borrower principal) (loan-amount uint))
    (let 
        (
            (current-profile (default-to 
                {
                    total-borrowed: u0,
                    total-repaid: u0,
                    active-loans-count: u0,
                    completed-loans: u0,
                    defaulted-loans: u0,
                    credit-score: u650, ;; Starting credit score
                    last-loan-date: u0,
                    average-repayment-time: u0,
                    total-collateral-posted: u0
                }
                (map-get? borrower-profiles { borrower: borrower })
            ))
        )
        (map-set borrower-profiles
            { borrower: borrower }
            (merge current-profile {
                total-borrowed: (+ (get total-borrowed current-profile) loan-amount),
                active-loans-count: (+ (get active-loans-count current-profile) u1),
                last-loan-date: block-height
            })
        )
        (ok true)
    )
)

;; Create payment schedule for a loan
(define-private (create-payment-schedule (loan-id uint) (principal uint) (interest-rate uint) (duration-days uint))
    (let 
        (
            (monthly-payments (/ duration-days u30)) ;; Approximate monthly payments
            (total-interest (/ (* principal interest-rate duration-days) (* u365 u10000)))
            (monthly-amount (/ (+ principal total-interest) monthly-payments))
        )
        ;; Simplified: create first payment (would iterate for all payments in production)
        (map-set payment-schedule
            { loan-id: loan-id, payment-number: u1 }
            {
                due-amount: monthly-amount,
                due-block: (+ block-height (* u30 u144)), ;; ~30 days
                paid-amount: u0,
                paid-block: none,
                interest-portion: (/ total-interest monthly-payments),
                principal-portion: (/ principal monthly-payments),
                late-fee: u0,
                status: u"pending"
            }
        )
        (ok true)
    )
)

;; Calculate total amount due for a loan
(define-private (calculate-total-due (loan-id uint))
    (let 
        (
            (loan-info (unwrap-panic (map-get? loans { loan-id: loan-id })))
            (principal (get principal-amount loan-info))
            (interest-rate (get interest-rate loan-info))
            (duration-days (get duration-days loan-info))
        )
        (+ principal (/ (* principal interest-rate duration-days) (* u365 u10000)))
    )
)

;; Calculate outstanding debt for liquidation
(define-private (calculate-outstanding-debt (loan-id uint))
    (let 
        (
            (loan-info (unwrap-panic (map-get? loans { loan-id: loan-id })))
            (total-due (calculate-total-due loan-id))
            (total-repaid (get total-repaid loan-info))
        )
        (if (> total-due total-repaid)
            (- total-due total-repaid)
            u0
        )
    )
)

;; Complete loan repayment
(define-private (complete-loan-repayment (loan-id uint))
    (let 
        (
            (loan-info (unwrap-panic (map-get? loans { loan-id: loan-id })))
            (collateral-info (unwrap-panic (map-get? collateral-positions { loan-id: loan-id })))
        )
        ;; Update loan status
        (map-set loans
            { loan-id: loan-id }
            (merge loan-info { status: u"repaid" })
        )
        
        ;; Return collateral to borrower
        (try! (as-contract (stx-transfer? (get locked-amount collateral-info) tx-sender (get borrower loan-info))))
        
        ;; Update counters
        (var-set total-active-loans (- (var-get total-active-loans) u1))
        
        (ok true)
    )
)

;; Read-only Functions

;; Get loan information
(define-read-only (get-loan (loan-id uint))
    (map-get? loans { loan-id: loan-id })
)

;; Get lender information
(define-read-only (get-lender (lender-id uint))
    (map-get? lenders { lender-id: lender-id })
)

;; Get borrower profile
(define-read-only (get-borrower-profile (borrower principal))
    (map-get? borrower-profiles { borrower: borrower })
)

;; Get collateral position
(define-read-only (get-collateral-position (loan-id uint))
    (map-get? collateral-positions { loan-id: loan-id })
)

;; Get liquidation record
(define-read-only (get-liquidation (loan-id uint))
    (map-get? liquidations { loan-id: loan-id })
)

;; Get payment schedule
(define-read-only (get-payment-schedule (loan-id uint) (payment-number uint))
    (map-get? payment-schedule { loan-id: loan-id, payment-number: payment-number })
)

;; Get platform statistics
(define-read-only (get-platform-stats)
    {
        total-loans: (var-get total-loans),
        active-loans: (var-get total-active-loans),
        total-volume: (var-get total-volume),
        protocol-treasury: (var-get protocol-treasury),
        next-loan-id: (var-get next-loan-id)
    }
)

;; Calculate current interest rate based on utilization
(define-read-only (get-current-interest-rate)
    ;; Simplified interest rate model
    ;; In production, would use complex utilization-based model
    u500 ;; 5% base rate
)

;; Check if loan is liquidatable
(define-read-only (is-loan-liquidatable (loan-id uint))
    (match (map-get? loans { loan-id: loan-id })
        loan-info 
            (and 
                (is-eq (get status loan-info) u"active")
                (<= (get collateral-ratio loan-info) liquidation-threshold)
            )
        false
    )
)


;; title: loan-matcher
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

