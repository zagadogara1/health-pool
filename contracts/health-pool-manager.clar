;; Health Pool Manager Contract
;; Manages community health insurance pools with member enrollment, premium collection, and governance

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-insufficient-funds (err u103))
(define-constant err-invalid-amount (err u104))
(define-constant err-pool-full (err u105))
(define-constant err-not-member (err u106))
(define-constant err-already-member (err u107))
(define-constant err-pool-inactive (err u108))
(define-constant err-governance-period-active (err u109))
(define-constant err-already-voted (err u110))

;; Data structures
(define-map health-pools
  { pool-id: uint }
  {
    name: (string-ascii 64),
    creator: principal,
    premium-amount: uint,
    max-members: uint,
    current-members: uint,
    total-reserves: uint,
    is-active: bool,
    created-at: uint,
    governance-threshold: uint,
    min-reserve-ratio: uint
  }
)

(define-map pool-members
  { pool-id: uint, member: principal }
  {
    joined-at: uint,
    premiums-paid: uint,
    last-payment: uint,
    is-active: bool,
    coverage-level: uint,
    risk-score: uint
  }
)

(define-map governance-proposals
  { proposal-id: uint }
  {
    pool-id: uint,
    proposer: principal,
    title: (string-ascii 128),
    description: (string-ascii 512),
    proposal-type: uint, ;; 1=premium-change, 2=coverage-change, 3=governance-change
    new-value: uint,
    votes-for: uint,
    votes-against: uint,
    voting-deadline: uint,
    is-executed: bool,
    created-at: uint
  }
)

(define-map member-votes
  { proposal-id: uint, member: principal }
  { vote: bool, voted-at: uint }
)

(define-map premium-payments
  { pool-id: uint, member: principal, payment-id: uint }
  {
    amount: uint,
    payment-date: uint,
    period-start: uint,
    period-end: uint
  }
)

(define-map pool-statistics
  { pool-id: uint }
  {
    total-premiums-collected: uint,
    total-claims-paid: uint,
    member-turnover-rate: uint,
    average-risk-score: uint,
    financial-health-score: uint
  }
)

;; Data variables
(define-data-var next-pool-id uint u1)
(define-data-var next-proposal-id uint u1)
(define-data-var platform-fee-rate uint u25) ;; 0.25%
(define-data-var minimum-pool-size uint u50)
(define-data-var maximum-pool-size uint u2000)
(define-data-var governance-voting-period uint u1440) ;; 1440 blocks (~10 days)

;; Public functions

;; Create a new health insurance pool
(define-public (create-pool 
    (name (string-ascii 64))
    (premium-amount uint)
    (max-members uint)
    (governance-threshold uint))
  (let (
    (pool-id (var-get next-pool-id))
  )
    (asserts! (> premium-amount u0) err-invalid-amount)
    (asserts! (and (>= max-members (var-get minimum-pool-size)) 
                   (<= max-members (var-get maximum-pool-size))) err-invalid-amount)
    (asserts! (and (>= governance-threshold u10) (<= governance-threshold u90)) err-invalid-amount)
    
    (map-set health-pools
      { pool-id: pool-id }
      {
        name: name,
        creator: tx-sender,
        premium-amount: premium-amount,
        max-members: max-members,
        current-members: u0,
        total-reserves: u0,
        is-active: true,
        created-at: block-height,
        governance-threshold: governance-threshold,
        min-reserve-ratio: u20 ;; 20% minimum reserve ratio
      }
    )
    
    (map-set pool-statistics
      { pool-id: pool-id }
      {
        total-premiums-collected: u0,
        total-claims-paid: u0,
        member-turnover-rate: u0,
        average-risk-score: u50, ;; Default medium risk
        financial-health-score: u100 ;; Start with perfect health
      }
    )
    
    (var-set next-pool-id (+ pool-id u1))
    (ok pool-id)
  )
)

;; Join a health insurance pool
(define-public (join-pool (pool-id uint) (risk-score uint))
  (let (
    (pool (unwrap! (map-get? health-pools { pool-id: pool-id }) err-not-found))
    (existing-member (map-get? pool-members { pool-id: pool-id, member: tx-sender }))
  )
    (asserts! (is-none existing-member) err-already-member)
    (asserts! (get is-active pool) err-pool-inactive)
    (asserts! (< (get current-members pool) (get max-members pool)) err-pool-full)
    (asserts! (and (>= risk-score u1) (<= risk-score u100)) err-invalid-amount)
    
    ;; Add member to pool
    (map-set pool-members
      { pool-id: pool-id, member: tx-sender }
      {
        joined-at: block-height,
        premiums-paid: u0,
        last-payment: u0,
        is-active: true,
        coverage-level: u1, ;; Basic coverage
        risk-score: risk-score
      }
    )
    
    ;; Update pool member count
    (map-set health-pools
      { pool-id: pool-id }
      (merge pool { current-members: (+ (get current-members pool) u1) })
    )
    
    (ok true)
  )
)

;; Pay premium for pool membership
(define-public (pay-premium (pool-id uint) (payment-id uint))
  (let (
    (pool (unwrap! (map-get? health-pools { pool-id: pool-id }) err-not-found))
    (member-info (unwrap! (map-get? pool-members { pool-id: pool-id, member: tx-sender }) err-not-member))
    (premium-amount (get premium-amount pool))
    (platform-fee (/ (* premium-amount (var-get platform-fee-rate)) u10000))
    (pool-contribution (- premium-amount platform-fee))
  )
    (asserts! (get is-active pool) err-pool-inactive)
    (asserts! (get is-active member-info) err-not-member)
    (asserts! (>= (stx-get-balance tx-sender) premium-amount) err-insufficient-funds)
    
    ;; Transfer premium payment
    (try! (stx-transfer? premium-amount tx-sender (as-contract tx-sender)))
    
    ;; Record premium payment
    (map-set premium-payments
      { pool-id: pool-id, member: tx-sender, payment-id: payment-id }
      {
        amount: premium-amount,
        payment-date: block-height,
        period-start: block-height,
        period-end: (+ block-height u2160) ;; 15 days coverage
      }
    )
    
    ;; Update member info
    (map-set pool-members
      { pool-id: pool-id, member: tx-sender }
      (merge member-info {
        premiums-paid: (+ (get premiums-paid member-info) premium-amount),
        last-payment: block-height
      })
    )
    
    ;; Update pool reserves
    (map-set health-pools
      { pool-id: pool-id }
      (merge pool { total-reserves: (+ (get total-reserves pool) pool-contribution) })
    )
    
    ;; Update pool statistics
    (let (
      (stats (unwrap! (map-get? pool-statistics { pool-id: pool-id }) err-not-found))
    )
      (map-set pool-statistics
        { pool-id: pool-id }
        (merge stats {
          total-premiums-collected: (+ (get total-premiums-collected stats) premium-amount)
        })
      )
    )
    
    (ok true)
  )
)

;; Create governance proposal
(define-public (create-proposal 
    (pool-id uint)
    (title (string-ascii 128))
    (description (string-ascii 512))
    (proposal-type uint)
    (new-value uint))
  (let (
    (pool (unwrap! (map-get? health-pools { pool-id: pool-id }) err-not-found))
    (member-info (unwrap! (map-get? pool-members { pool-id: pool-id, member: tx-sender }) err-not-member))
    (proposal-id (var-get next-proposal-id))
  )
    (asserts! (get is-active pool) err-pool-inactive)
    (asserts! (get is-active member-info) err-not-member)
    (asserts! (and (>= proposal-type u1) (<= proposal-type u3)) err-invalid-amount)
    
    (map-set governance-proposals
      { proposal-id: proposal-id }
      {
        pool-id: pool-id,
        proposer: tx-sender,
        title: title,
        description: description,
        proposal-type: proposal-type,
        new-value: new-value,
        votes-for: u0,
        votes-against: u0,
        voting-deadline: (+ block-height (var-get governance-voting-period)),
        is-executed: false,
        created-at: block-height
      }
    )
    
    (var-set next-proposal-id (+ proposal-id u1))
    (ok proposal-id)
  )
)

;; Vote on governance proposal
(define-public (vote-on-proposal (proposal-id uint) (vote bool))
  (let (
    (proposal (unwrap! (map-get? governance-proposals { proposal-id: proposal-id }) err-not-found))
    (pool-id (get pool-id proposal))
    (member-info (unwrap! (map-get? pool-members { pool-id: pool-id, member: tx-sender }) err-not-member))
    (existing-vote (map-get? member-votes { proposal-id: proposal-id, member: tx-sender }))
  )
    (asserts! (is-none existing-vote) err-already-voted)
    (asserts! (get is-active member-info) err-not-member)
    (asserts! (< block-height (get voting-deadline proposal)) err-governance-period-active)
    (asserts! (not (get is-executed proposal)) err-governance-period-active)
    
    ;; Record vote
    (map-set member-votes
      { proposal-id: proposal-id, member: tx-sender }
      { vote: vote, voted-at: block-height }
    )
    
    ;; Update proposal vote counts
    (map-set governance-proposals
      { proposal-id: proposal-id }
      (merge proposal {
        votes-for: (if vote (+ (get votes-for proposal) u1) (get votes-for proposal)),
        votes-against: (if vote (get votes-against proposal) (+ (get votes-against proposal) u1))
      })
    )
    
    (ok true)
  )
)

;; Execute approved governance proposal
(define-public (execute-proposal (proposal-id uint))
  (let (
    (proposal (unwrap! (map-get? governance-proposals { proposal-id: proposal-id }) err-not-found))
    (pool-id (get pool-id proposal))
    (pool (unwrap! (map-get? health-pools { pool-id: pool-id }) err-not-found))
    (total-votes (+ (get votes-for proposal) (get votes-against proposal)))
    (threshold-votes (/ (* (get current-members pool) (get governance-threshold pool)) u100))
  )
    (asserts! (>= block-height (get voting-deadline proposal)) err-governance-period-active)
    (asserts! (not (get is-executed proposal)) err-governance-period-active)
    (asserts! (>= total-votes threshold-votes) err-insufficient-funds)
    (asserts! (> (get votes-for proposal) (get votes-against proposal)) err-unauthorized)
    
    ;; Execute proposal based on type
    (if (is-eq (get proposal-type proposal) u1) ;; Premium change
      (map-set health-pools
        { pool-id: pool-id }
        (merge pool { premium-amount: (get new-value proposal) })
      )
      (if (is-eq (get proposal-type proposal) u2) ;; Coverage change - placeholder
        (ok true)
        (if (is-eq (get proposal-type proposal) u3) ;; Governance change
          (map-set health-pools
            { pool-id: pool-id }
            (merge pool { governance-threshold: (get new-value proposal) })
          )
          (ok true)
        )
      )
    )
    
    ;; Mark proposal as executed
    (map-set governance-proposals
      { proposal-id: proposal-id }
      (merge proposal { is-executed: true })
    )
    
    (ok true)
  )
)

;; Administrative functions

;; Deactivate pool (owner only)
(define-public (deactivate-pool (pool-id uint))
  (let (
    (pool (unwrap! (map-get? health-pools { pool-id: pool-id }) err-not-found))
  )
    (asserts! (or (is-eq tx-sender contract-owner) (is-eq tx-sender (get creator pool))) err-owner-only)
    
    (map-set health-pools
      { pool-id: pool-id }
      (merge pool { is-active: false })
    )
    (ok true)
  )
)

;; Update platform fee rate (owner only)
(define-public (set-platform-fee-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-rate u500) err-invalid-amount) ;; Max 5%
    (var-set platform-fee-rate new-rate)
    (ok true)
  )
)

;; Read-only functions

;; Get pool information
(define-read-only (get-pool-info (pool-id uint))
  (map-get? health-pools { pool-id: pool-id })
)

;; Get member information
(define-read-only (get-member-info (pool-id uint) (member principal))
  (map-get? pool-members { pool-id: pool-id, member: member })
)

;; Get pool statistics
(define-read-only (get-pool-statistics (pool-id uint))
  (map-get? pool-statistics { pool-id: pool-id })
)

;; Get proposal information
(define-read-only (get-proposal-info (proposal-id uint))
  (map-get? governance-proposals { proposal-id: proposal-id })
)

;; Check if member has voted on proposal
(define-read-only (has-voted (proposal-id uint) (member principal))
  (is-some (map-get? member-votes { proposal-id: proposal-id, member: member }))
)

;; Get premium payment record
(define-read-only (get-premium-payment (pool-id uint) (member principal) (payment-id uint))
  (map-get? premium-payments { pool-id: pool-id, member: member, payment-id: payment-id })
)

;; Check if member's coverage is active
(define-read-only (is-coverage-active (pool-id uint) (member principal))
  (match (map-get? pool-members { pool-id: pool-id, member: member })
    member-info (and 
      (get is-active member-info)
      (> (+ (get last-payment member-info) u2160) block-height) ;; Coverage valid for 15 days
    )
    false
  )
)

;; Get platform configuration
(define-read-only (get-platform-config)
  {
    platform-fee-rate: (var-get platform-fee-rate),
    minimum-pool-size: (var-get minimum-pool-size),
    maximum-pool-size: (var-get maximum-pool-size),
    governance-voting-period: (var-get governance-voting-period),
    next-pool-id: (var-get next-pool-id),
    next-proposal-id: (var-get next-proposal-id)
  }
)


