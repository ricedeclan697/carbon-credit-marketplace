;; Credit Exchange Contract for Carbon Credit Marketplace
;; Facilitates carbon credit tokenization, trading, and retirement

;; Constants
(define-constant ERR-UNAUTHORIZED (err u200))
(define-constant ERR-CREDIT-NOT-FOUND (err u201))
(define-constant ERR-INSUFFICIENT-BALANCE (err u202))
(define-constant ERR-INVALID-AMOUNT (err u203))
(define-constant ERR-CREDIT-RETIRED (err u204))
(define-constant ERR-PRICE-TOO-LOW (err u205))
(define-constant ERR-ORDER-NOT-FOUND (err u206))
(define-constant ERR-INVALID-BUYER (err u207))
(define-constant ERR-MARKET-CLOSED (err u208))

;; Trading configuration constants
(define-constant MIN-TRADE-AMOUNT u1000) ;; Minimum 1000 micro-credits
(define-constant MAX-TRADE-AMOUNT u100000000) ;; Maximum 100M micro-credits
(define-constant PLATFORM-FEE-RATE u25) ;; 0.25% platform fee (25 basis points)
(define-constant MIN-PRICE u100) ;; Minimum price per credit

;; Data Variables
(define-data-var order-counter uint u0)
(define-data-var total-credits-traded uint u0)
(define-data-var total-credits-retired uint u0)
(define-data-var platform-fees-collected uint u0)

;; Data Maps
(define-map credit-balances
  { holder: principal, project-id: uint }
  {
    balance: uint,
    vintage-year: uint,
    last-updated: uint
  }
)

(define-map trading-orders
  { order-id: uint }
  {
    seller: principal,
    project-id: uint,
    amount: uint,
    price-per-credit: uint,
    order-type: (string-ascii 10),
    created-at: uint,
    expires-at: uint,
    is-active: bool,
    is-filled: bool
  }
)

(define-map trade-executions
  { trade-id: uint }
  {
    order-id: uint,
    buyer: principal,
    seller: principal,
    project-id: uint,
    amount: uint,
    price-per-credit: uint,
    total-price: uint,
    platform-fee: uint,
    executed-at: uint
  }
)

(define-map retired-credits
  { retirement-id: uint }
  {
    holder: principal,
    project-id: uint,
    amount: uint,
    retirement-reason: (string-ascii 100),
    retired-at: uint,
    certificate-hash: (buff 32)
  }
)

(define-map price-history
  { project-id: uint, period: uint }
  {
    opening-price: uint,
    closing-price: uint,
    high-price: uint,
    low-price: uint,
    volume: uint,
    trades-count: uint
  }
)

(define-map user-portfolios
  { user: principal }
  {
    total-credits-owned: uint,
    total-credits-sold: uint,
    total-credits-bought: uint,
    total-credits-retired: uint,
    total-trading-volume: uint
  }
)

;; Private Functions

;; Calculate platform fee
(define-private (calculate-platform-fee (total-price uint))
  (/ (* total-price PLATFORM-FEE-RATE) u10000)
)

;; Update price history
(define-private (update-price-history (project-id uint) (price uint) (amount uint))
  (let
    (
      (current-period (/ block-height u144)) ;; Daily periods
      (existing-data (map-get? price-history { project-id: project-id, period: current-period }))
    )
    (match existing-data
      data
      (map-set price-history
        { project-id: project-id, period: current-period }
        {
          opening-price: (get opening-price data),
          closing-price: price,
          high-price: (if (> price (get high-price data)) price (get high-price data)),
          low-price: (if (< price (get low-price data)) price (get low-price data)),
          volume: (+ (get volume data) amount),
          trades-count: (+ (get trades-count data) u1)
        }
      )
      (map-set price-history
        { project-id: project-id, period: current-period }
        {
          opening-price: price,
          closing-price: price,
          high-price: price,
          low-price: price,
          volume: amount,
          trades-count: u1
        }
      )
    )
    (ok true)
  )
)

;; Update user portfolio
(define-private (update-user-portfolio (user principal) (credits-bought uint) (credits-sold uint) (trading-volume uint))
  (let
    (
      (current-portfolio (default-to 
                         { total-credits-owned: u0, total-credits-sold: u0, total-credits-bought: u0, 
                           total-credits-retired: u0, total-trading-volume: u0 }
                         (map-get? user-portfolios { user: user })))
    )
    (map-set user-portfolios
      { user: user }
      {
        total-credits-owned: (+ (get total-credits-owned current-portfolio) credits-bought (- credits-sold)),
        total-credits-sold: (+ (get total-credits-sold current-portfolio) credits-sold),
        total-credits-bought: (+ (get total-credits-bought current-portfolio) credits-bought),
        total-credits-retired: (get total-credits-retired current-portfolio),
        total-trading-volume: (+ (get total-trading-volume current-portfolio) trading-volume)
      }
    )
    (ok true)
  )
)

;; Check if order is expired
(define-private (is-order-expired (order-id uint))
  (match (map-get? trading-orders { order-id: order-id })
    order-data (>= block-height (get expires-at order-data))
    true
  )
)

;; Public Functions

;; Issue credits to project developer (called by certifier contract)
(define-public (issue-credits (holder principal) (project-id uint) (amount uint) (vintage-year uint))
  (let
    (
      (current-balance (default-to { balance: u0, vintage-year: vintage-year, last-updated: block-height }
                                   (map-get? credit-balances { holder: holder, project-id: project-id })))
    )
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    
    (map-set credit-balances
      { holder: holder, project-id: project-id }
      {
        balance: (+ (get balance current-balance) amount),
        vintage-year: vintage-year,
        last-updated: block-height
      }
    )
    
    (ok amount)
  )
)

;; Create sell order
(define-public (create-sell-order (project-id uint) (amount uint) (price-per-credit uint) (expires-in uint))
  (let
    (
      (order-id (+ (var-get order-counter) u1))
      (current-balance (unwrap! (map-get? credit-balances { holder: tx-sender, project-id: project-id }) ERR-CREDIT-NOT-FOUND))
    )
    (asserts! (>= (get balance current-balance) amount) ERR-INSUFFICIENT-BALANCE)
    (asserts! (>= amount MIN-TRADE-AMOUNT) ERR-INVALID-AMOUNT)
    (asserts! (<= amount MAX-TRADE-AMOUNT) ERR-INVALID-AMOUNT)
    (asserts! (>= price-per-credit MIN-PRICE) ERR-PRICE-TOO-LOW)
    
    ;; Lock credits for sale
    (map-set credit-balances
      { holder: tx-sender, project-id: project-id }
      (merge current-balance { balance: (- (get balance current-balance) amount) })
    )
    
    ;; Create order
    (map-set trading-orders
      { order-id: order-id }
      {
        seller: tx-sender,
        project-id: project-id,
        amount: amount,
        price-per-credit: price-per-credit,
        order-type: "sell",
        created-at: block-height,
        expires-at: (+ block-height expires-in),
        is-active: true,
        is-filled: false
      }
    )
    
    (var-set order-counter order-id)
    (ok order-id)
  )
)

;; Execute trade (buy credits)
(define-public (execute-trade (order-id uint) (amount-to-buy uint))
  (let
    (
      (order-data (unwrap! (map-get? trading-orders { order-id: order-id }) ERR-ORDER-NOT-FOUND))
      (trade-id (+ (var-get order-counter) u1000000)) ;; Use different range for trades
    )
    (asserts! (get is-active order-data) ERR-ORDER-NOT-FOUND)
    (asserts! (not (is-order-expired order-id)) ERR-ORDER-NOT-FOUND)
    (asserts! (not (is-eq tx-sender (get seller order-data))) ERR-INVALID-BUYER)
    (asserts! (>= (get amount order-data) amount-to-buy) ERR-INVALID-AMOUNT)
    (asserts! (> amount-to-buy u0) ERR-INVALID-AMOUNT)
    
    (let
      (
        (total-price (* amount-to-buy (get price-per-credit order-data)))
        (platform-fee (calculate-platform-fee total-price))
        (seller-proceeds (- total-price platform-fee))
        (project-id (get project-id order-data))
        (seller (get seller order-data))
      )
      ;; Transfer credits to buyer
      (let
        (
          (buyer-balance (default-to { balance: u0, vintage-year: u2024, last-updated: block-height }
                                     (map-get? credit-balances { holder: tx-sender, project-id: project-id })))
        )
        (map-set credit-balances
          { holder: tx-sender, project-id: project-id }
          (merge buyer-balance { balance: (+ (get balance buyer-balance) amount-to-buy) })
        )
      )
      
      ;; Update or close seller order
      (let
        (
          (remaining-amount (- (get amount order-data) amount-to-buy))
        )
        (if (is-eq remaining-amount u0)
          ;; Order fully filled
          (map-set trading-orders
            { order-id: order-id }
            (merge order-data { is-filled: true, is-active: false })
          )
          ;; Partial fill
          (map-set trading-orders
            { order-id: order-id }
            (merge order-data { amount: remaining-amount })
          )
        )
      )
      
      ;; Record trade execution
      (map-set trade-executions
        { trade-id: trade-id }
        {
          order-id: order-id,
          buyer: tx-sender,
          seller: seller,
          project-id: project-id,
          amount: amount-to-buy,
          price-per-credit: (get price-per-credit order-data),
          total-price: total-price,
          platform-fee: platform-fee,
          executed-at: block-height
        }
      )
      
      ;; Update statistics
      (var-set total-credits-traded (+ (var-get total-credits-traded) amount-to-buy))
      (var-set platform-fees-collected (+ (var-get platform-fees-collected) platform-fee))
      
      ;; Update price history
      (unwrap! (update-price-history project-id (get price-per-credit order-data) amount-to-buy) ERR-INVALID-AMOUNT)
      
      ;; Update user portfolios
      (unwrap! (update-user-portfolio tx-sender amount-to-buy u0 total-price) ERR-INVALID-AMOUNT)
      (unwrap! (update-user-portfolio seller u0 amount-to-buy total-price) ERR-INVALID-AMOUNT)
      
      (ok trade-id)
    )
  )
)

;; Retire credits for compliance or voluntary purposes
(define-public (retire-credits (project-id uint) (amount uint) (retirement-reason (string-ascii 100)))
  (let
    (
      (current-balance (unwrap! (map-get? credit-balances { holder: tx-sender, project-id: project-id }) ERR-CREDIT-NOT-FOUND))
      (retirement-id (+ (var-get order-counter) u2000000)) ;; Use different range for retirements
    )
    (asserts! (>= (get balance current-balance) amount) ERR-INSUFFICIENT-BALANCE)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    
    ;; Reduce balance
    (map-set credit-balances
      { holder: tx-sender, project-id: project-id }
      (merge current-balance { balance: (- (get balance current-balance) amount) })
    )
    
    ;; Record retirement
    (map-set retired-credits
      { retirement-id: retirement-id }
      {
        holder: tx-sender,
        project-id: project-id,
        amount: amount,
        retirement-reason: retirement-reason,
        retired-at: block-height,
        certificate-hash: (hash160 (concat (concat (unwrap-panic (to-consensus-buff? tx-sender)) 
                                                   (unwrap-panic (to-consensus-buff? amount)))
                                           (unwrap-panic (to-consensus-buff? block-height))))
      }
    )
    
    ;; Update statistics
    (var-set total-credits-retired (+ (var-get total-credits-retired) amount))
    
    ;; Update user portfolio
    (let
      (
        (current-portfolio (default-to 
                           { total-credits-owned: u0, total-credits-sold: u0, total-credits-bought: u0, 
                             total-credits-retired: u0, total-trading-volume: u0 }
                           (map-get? user-portfolios { user: tx-sender })))
      )
      (map-set user-portfolios
        { user: tx-sender }
        (merge current-portfolio { 
          total-credits-retired: (+ (get total-credits-retired current-portfolio) amount),
          total-credits-owned: (- (get total-credits-owned current-portfolio) amount)
        })
      )
    )
    
    (ok retirement-id)
  )
)

;; Cancel active order
(define-public (cancel-order (order-id uint))
  (let
    (
      (order-data (unwrap! (map-get? trading-orders { order-id: order-id }) ERR-ORDER-NOT-FOUND))
    )
    (asserts! (is-eq tx-sender (get seller order-data)) ERR-UNAUTHORIZED)
    (asserts! (get is-active order-data) ERR-ORDER-NOT-FOUND)
    
    ;; Return locked credits to seller
    (let
      (
        (current-balance (unwrap! (map-get? credit-balances { holder: tx-sender, project-id: (get project-id order-data) }) ERR-CREDIT-NOT-FOUND))
      )
      (map-set credit-balances
        { holder: tx-sender, project-id: (get project-id order-data) }
        (merge current-balance { balance: (+ (get balance current-balance) (get amount order-data)) })
      )
    )
    
    ;; Deactivate order
    (map-set trading-orders
      { order-id: order-id }
      (merge order-data { is-active: false })
    )
    
    (ok true)
  )
)

;; Read-only Functions

;; Get credit balance
(define-read-only (get-credit-balance (holder principal) (project-id uint))
  (map-get? credit-balances { holder: holder, project-id: project-id })
)

;; Get trading order
(define-read-only (get-trading-order (order-id uint))
  (map-get? trading-orders { order-id: order-id })
)

;; Get trade execution details
(define-read-only (get-trade-execution (trade-id uint))
  (map-get? trade-executions { trade-id: trade-id })
)

;; Get retirement certificate
(define-read-only (get-retirement-certificate (retirement-id uint))
  (map-get? retired-credits { retirement-id: retirement-id })
)

;; Get price history
(define-read-only (get-price-history (project-id uint) (period uint))
  (map-get? price-history { project-id: project-id, period: period })
)

;; Get user portfolio
(define-read-only (get-user-portfolio (user principal))
  (map-get? user-portfolios { user: user })
)

;; Get market statistics
(define-read-only (get-market-stats)
  {
    total-credits-traded: (var-get total-credits-traded),
    total-credits-retired: (var-get total-credits-retired),
    platform-fees-collected: (var-get platform-fees-collected),
    total-orders: (var-get order-counter),
    current-block: block-height
  }
)

;; Get current market price for project (latest trade)
(define-read-only (get-current-price (project-id uint))
  (let
    (
      (current-period (/ block-height u144))
      (price-data (map-get? price-history { project-id: project-id, period: current-period }))
    )
    (match price-data
      data (get closing-price data)
      u0
    )
  )
)

;; Get active orders for project
(define-read-only (get-project-orders (project-id uint))
  (let
    (
      ;; Simplified - would need better indexing in production
      (order-ids (list u1 u2 u3 u4 u5))
    )
    (map get-order-if-matches order-ids)
  )
)

(define-private (get-order-if-matches (order-id uint))
  (match (map-get? trading-orders { order-id: order-id })
    order-data
    (if (get is-active order-data)
      (some order-data)
      none)
    none
  )
)

;; Check if credits are available for trading
(define-read-only (get-available-credits (holder principal) (project-id uint))
  (match (map-get? credit-balances { holder: holder, project-id: project-id })
    balance-data (get balance balance-data)
    u0
  )
)

;; Get retirement status
(define-read-only (is-retirement-valid (retirement-id uint))
  (is-some (map-get? retired-credits { retirement-id: retirement-id }))
)


;; title: credit-exchange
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

