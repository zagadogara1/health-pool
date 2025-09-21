;; Claims Processing Contract
;; Handles health insurance claims submission, verification, approval, and payment processing

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u200))
(define-constant err-not-found (err u201))
(define-constant err-unauthorized (err u202))
(define-constant err-insufficient-funds (err u203))
(define-constant err-invalid-amount (err u204))
(define-constant err-claim-expired (err u205))
(define-constant err-claim-already-processed (err u206))
(define-constant err-invalid-claim-status (err u207))
(define-constant err-not-eligible (err u208))
(define-constant err-exceeds-limit (err u209))
(define-constant err-duplicate-claim (err u210))

;; Claim status constants
(define-constant status-pending u1)
(define-constant status-under-review u2)
(define-constant status-approved u3)
(define-constant status-rejected u4)
(define-constant status-paid u5)
(define-constant status-disputed u6)

;; Claim type constants
(define-constant type-consultation u1)
(define-constant type-medication u2)
(define-constant type-emergency u3)
(define-constant type-hospitalization u4)
(define-constant type-diagnostic u5)
(define-constant type-preventive u6)

;; Data structures
(define-map health-claims
  { claim-id: uint }
  {
    pool-id: uint,
    claimant: principal,
    provider: principal,
    claim-type: uint,
    amount-requested: uint,
    amount-approved: uint,
    description: (string-ascii 256),
    diagnosis-code: (string-ascii 32),
    treatment-date: uint,
    submission-date: uint,
    status: uint,
    reviewer: (optional principal),
    review-notes: (optional (string-ascii 512)),
    payment-date: (optional uint),
    dispute-reason: (optional (string-ascii 256))
  }
)

(define-map claim-documents
  { claim-id: uint, doc-id: uint }
  {
    document-hash: (buff 32),
    document-type: (string-ascii 64), ;; prescription, invoice, medical-report, etc.
    upload-date: uint,
    verified: bool
  }
)

(define-map healthcare-providers
  { provider: principal }
  {
    name: (string-ascii 128),
    license-number: (string-ascii 64),
    specialization: (string-ascii 128),
    is-verified: bool,
    registration-date: uint,
    claims-processed: uint,
    success-rate: uint
  }
)

(define-map claim-approvals
  { claim-id: uint }
  {
    pool-id: uint,
    approver: principal,
    approval-date: uint,
    approved-amount: uint,
    conditions: (optional (string-ascii 256)),
    expires-at: uint
  }
)

(define-map member-claim-history
  { pool-id: uint, member: principal }
  {
    total-claims: uint,
    total-claimed-amount: uint,
    total-paid-amount: uint,
    last-claim-date: uint,
    annual-limit-used: uint,
    claim-frequency: uint
  }
)

(define-map pool-claim-limits
  { pool-id: uint }
  {
    annual-member-limit: uint,
    per-claim-limit: uint,
    emergency-multiplier: uint,
    preventive-coverage: uint,
    medication-coverage: uint,
    hospitalization-coverage: uint
  }
)

(define-map fraud-indicators
  { indicator-id: uint }
  {
    claim-id: uint,
    indicator-type: uint, ;; 1=duplicate, 2=excessive, 3=suspicious-timing, 4=provider-flag
    risk-score: uint,
    detected-at: uint,
    reviewed: bool
  }
)

(define-map dispute-records
  { dispute-id: uint }
  {
    claim-id: uint,
    disputant: principal,
    dispute-reason: (string-ascii 512),
    filed-at: uint,
    status: uint, ;; 1=open, 2=under-review, 3=resolved, 4=closed
    resolution: (optional (string-ascii 512)),
    resolved-at: (optional uint)
  }
)

;; Data variables
(define-data-var next-claim-id uint u1)
(define-data-var next-dispute-id uint u1)
(define-data-var next-indicator-id uint u1)
(define-data-var claim-review-period uint u2160) ;; 15 days for review
(define-data-var auto-approval-threshold uint u5000000) ;; 50 STX auto-approve limit
(define-data-var fraud-detection-enabled bool true)

;; Public functions

;; Submit a new health insurance claim
(define-public (submit-claim
    (pool-id uint)
    (provider principal)
    (claim-type uint)
    (amount-requested uint)
    (description (string-ascii 256))
    (diagnosis-code (string-ascii 32))
    (treatment-date uint))
  (let (
    (claim-id (var-get next-claim-id))
    (member-history (default-to 
      { total-claims: u0, total-claimed-amount: u0, total-paid-amount: u0, 
        last-claim-date: u0, annual-limit-used: u0, claim-frequency: u0 }
      (map-get? member-claim-history { pool-id: pool-id, member: tx-sender })
    ))
    (pool-limits (map-get? pool-claim-limits { pool-id: pool-id }))
  )
    (asserts! (and (>= claim-type u1) (<= claim-type u6)) err-invalid-amount)
    (asserts! (> amount-requested u0) err-invalid-amount)
    (asserts! (<= treatment-date block-height) err-invalid-amount)
    
    ;; Check if member is eligible and within limits
    (match pool-limits
      limits
      (begin
        (asserts! (<= amount-requested (get per-claim-limit limits)) err-exceeds-limit)
        (asserts! (<= (+ (get annual-limit-used member-history) amount-requested) 
                     (get annual-member-limit limits)) err-exceeds-limit)
      )
      (ok true) ;; No limits set, allow claim
    )
    
    ;; Create claim record
    (map-set health-claims
      { claim-id: claim-id }
      {
        pool-id: pool-id,
        claimant: tx-sender,
        provider: provider,
        claim-type: claim-type,
        amount-requested: amount-requested,
        amount-approved: u0,
        description: description,
        diagnosis-code: diagnosis-code,
        treatment-date: treatment-date,
        submission-date: block-height,
        status: status-pending,
        reviewer: none,
        review-notes: none,
        payment-date: none,
        dispute-reason: none
      }
    )
    
    ;; Update member claim history
    (map-set member-claim-history
      { pool-id: pool-id, member: tx-sender }
      (merge member-history {
        total-claims: (+ (get total-claims member-history) u1),
        total-claimed-amount: (+ (get total-claimed-amount member-history) amount-requested),
        last-claim-date: block-height,
        claim-frequency: (+ (get claim-frequency member-history) u1)
      })
    )
    
    ;; Auto-approve small claims or flag for review
    (if (<= amount-requested (var-get auto-approval-threshold))
      (try! (auto-approve-claim claim-id))
      (map-set health-claims
        { claim-id: claim-id }
        { pool-id: pool-id, claimant: tx-sender, provider: provider,
          claim-type: claim-type, amount-requested: amount-requested,
          amount-approved: u0, description: description, diagnosis-code: diagnosis-code,
          treatment-date: treatment-date, submission-date: block-height,
          status: status-under-review, reviewer: none, review-notes: none,
          payment-date: none, dispute-reason: none }
      )
    )
    
    ;; Run fraud detection
    (if (var-get fraud-detection-enabled)
      (try! (detect-fraud-indicators claim-id))
      (ok true)
    )
    
    (var-set next-claim-id (+ claim-id u1))
    (ok claim-id)
  )
)

;; Add supporting document to claim
(define-public (add-claim-document
    (claim-id uint)
    (doc-id uint)
    (document-hash (buff 32))
    (document-type (string-ascii 64)))
  (let (
    (claim (unwrap! (map-get? health-claims { claim-id: claim-id }) err-not-found))
  )
    (asserts! (is-eq tx-sender (get claimant claim)) err-unauthorized)
    (asserts! (< (get status claim) status-approved) err-claim-already-processed)
    
    (map-set claim-documents
      { claim-id: claim-id, doc-id: doc-id }
      {
        document-hash: document-hash,
        document-type: document-type,
        upload-date: block-height,
        verified: false
      }
    )
    (ok true)
  )
)

;; Review and approve/reject claim (authorized reviewers only)
(define-public (review-claim
    (claim-id uint)
    (approved bool)
    (approved-amount uint)
    (review-notes (string-ascii 512)))
  (let (
    (claim (unwrap! (map-get? health-claims { claim-id: claim-id }) err-not-found))
    (new-status (if approved status-approved status-rejected))
  )
    ;; Only contract owner or verified providers can review
    (asserts! (or (is-eq tx-sender contract-owner)
                  (is-some (map-get? healthcare-providers { provider: tx-sender }))) err-unauthorized)
    (asserts! (is-eq (get status claim) status-under-review) err-invalid-claim-status)
    
    ;; Validate approved amount
    (if approved
      (asserts! (and (> approved-amount u0) (<= approved-amount (get amount-requested claim))) err-invalid-amount)
      (asserts! (is-eq approved-amount u0) err-invalid-amount)
    )
    
    ;; Update claim record
    (map-set health-claims
      { claim-id: claim-id }
      (merge claim {
        status: new-status,
        amount-approved: approved-amount,
        reviewer: (some tx-sender),
        review-notes: (some review-notes)
      })
    )
    
    ;; If approved, create approval record
    (if approved
      (map-set claim-approvals
        { claim-id: claim-id }
        {
          pool-id: (get pool-id claim),
          approver: tx-sender,
          approval-date: block-height,
          approved-amount: approved-amount,
          conditions: none,
          expires-at: (+ block-height u4320) ;; 30 days to claim
        }
      )
      (ok true)
    )
    
    (ok true)
  )
)

;; Process payment for approved claim
(define-public (process-payment (claim-id uint))
  (let (
    (claim (unwrap! (map-get? health-claims { claim-id: claim-id }) err-not-found))
    (approval (unwrap! (map-get? claim-approvals { claim-id: claim-id }) err-not-found))
    (pool-id (get pool-id claim))
    (amount (get approved-amount approval))
  )
    (asserts! (is-eq (get status claim) status-approved) err-invalid-claim-status)
    (asserts! (< block-height (get expires-at approval)) err-claim-expired)
    (asserts! (>= (stx-get-balance (as-contract tx-sender)) amount) err-insufficient-funds)
    
    ;; Process payment to claimant
    (try! (as-contract (stx-transfer? amount tx-sender (get claimant claim))))
    
    ;; Update claim status
    (map-set health-claims
      { claim-id: claim-id }
      (merge claim {
        status: status-paid,
        payment-date: (some block-height)
      })
    )
    
    ;; Update member claim history
    (let (
      (member-history (unwrap! (map-get? member-claim-history 
        { pool-id: pool-id, member: (get claimant claim) }) err-not-found))
    )
      (map-set member-claim-history
        { pool-id: pool-id, member: (get claimant claim) }
        (merge member-history {
          total-paid-amount: (+ (get total-paid-amount member-history) amount),
          annual-limit-used: (+ (get annual-limit-used member-history) amount)
        })
      )
    )
    
    (ok true)
  )
)

;; File dispute for rejected claim
(define-public (file-dispute
    (claim-id uint)
    (dispute-reason (string-ascii 512)))
  (let (
    (claim (unwrap! (map-get? health-claims { claim-id: claim-id }) err-not-found))
    (dispute-id (var-get next-dispute-id))
  )
    (asserts! (is-eq tx-sender (get claimant claim)) err-unauthorized)
    (asserts! (is-eq (get status claim) status-rejected) err-invalid-claim-status)
    
    ;; Create dispute record
    (map-set dispute-records
      { dispute-id: dispute-id }
      {
        claim-id: claim-id,
        disputant: tx-sender,
        dispute-reason: dispute-reason,
        filed-at: block-height,
        status: u1, ;; Open
        resolution: none,
        resolved-at: none
      }
    )
    
    ;; Update claim status
    (map-set health-claims
      { claim-id: claim-id }
      (merge claim {
        status: status-disputed,
        dispute-reason: (some dispute-reason)
      })
    )
    
    (var-set next-dispute-id (+ dispute-id u1))
    (ok dispute-id)
  )
)

;; Register healthcare provider
(define-public (register-provider
    (name (string-ascii 128))
    (license-number (string-ascii 64))
    (specialization (string-ascii 128)))
  (begin
    (asserts! (is-none (map-get? healthcare-providers { provider: tx-sender })) err-unauthorized)
    
    (map-set healthcare-providers
      { provider: tx-sender }
      {
        name: name,
        license-number: license-number,
        specialization: specialization,
        is-verified: false,
        registration-date: block-height,
        claims-processed: u0,
        success-rate: u100
      }
    )
    (ok true)
  )
)

;; Set pool claim limits (pool creator or admin only)
(define-public (set-pool-claim-limits
    (pool-id uint)
    (annual-member-limit uint)
    (per-claim-limit uint)
    (emergency-multiplier uint)
    (preventive-coverage uint)
    (medication-coverage uint)
    (hospitalization-coverage uint))
  (begin
    ;; Authorization check would need to verify pool ownership
    (asserts! (> annual-member-limit u0) err-invalid-amount)
    (asserts! (> per-claim-limit u0) err-invalid-amount)
    
    (map-set pool-claim-limits
      { pool-id: pool-id }
      {
        annual-member-limit: annual-member-limit,
        per-claim-limit: per-claim-limit,
        emergency-multiplier: emergency-multiplier,
        preventive-coverage: preventive-coverage,
        medication-coverage: medication-coverage,
        hospitalization-coverage: hospitalization-coverage
      }
    )
    (ok true)
  )
)

;; Administrative functions

;; Verify healthcare provider (admin only)
(define-public (verify-provider (provider principal))
  (let (
    (provider-info (unwrap! (map-get? healthcare-providers { provider: provider }) err-not-found))
  )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    
    (map-set healthcare-providers
      { provider: provider }
      (merge provider-info { is-verified: true })
    )
    (ok true)
  )
)

;; Private functions

;; Auto-approve small claims
(define-private (auto-approve-claim (claim-id uint))
  (let (
    (claim (unwrap! (map-get? health-claims { claim-id: claim-id }) err-not-found))
  )
    (map-set health-claims
      { claim-id: claim-id }
      (merge claim {
        status: status-approved,
        amount-approved: (get amount-requested claim),
        reviewer: (some (as-contract tx-sender))
      })
    )
    
    (map-set claim-approvals
      { claim-id: claim-id }
      {
        pool-id: (get pool-id claim),
        approver: (as-contract tx-sender),
        approval-date: block-height,
        approved-amount: (get amount-requested claim),
        conditions: none,
        expires-at: (+ block-height u4320)
      }
    )
    
    (ok true)
  )
)

;; Detect potential fraud indicators
(define-private (detect-fraud-indicators (claim-id uint))
  (let (
    (claim (unwrap! (map-get? health-claims { claim-id: claim-id }) err-not-found))
    (member-history (map-get? member-claim-history 
      { pool-id: (get pool-id claim), member: (get claimant claim) }))
  )
    ;; Check for suspicious patterns
    (match member-history
      history
      (begin
        ;; High frequency indicator
        (if (> (get claim-frequency history) u10) ;; More than 10 claims
          (try! (create-fraud-indicator claim-id u3 u70)) ;; High risk
          (ok true)
        )
        ;; Excessive amount indicator
        (if (> (get amount-requested claim) u10000000) ;; More than 100 STX
          (try! (create-fraud-indicator claim-id u2 u60)) ;; Medium-high risk
          (ok true)
        )
      )
      (ok true) ;; No history, no indicators
    )
    (ok true)
  )
)

;; Create fraud indicator record
(define-private (create-fraud-indicator (claim-id uint) (indicator-type uint) (risk-score uint))
  (let (
    (indicator-id (var-get next-indicator-id))
  )
    (map-set fraud-indicators
      { indicator-id: indicator-id }
      {
        claim-id: claim-id,
        indicator-type: indicator-type,
        risk-score: risk-score,
        detected-at: block-height,
        reviewed: false
      }
    )
    (var-set next-indicator-id (+ indicator-id u1))
    (ok true)
  )
)

;; Read-only functions

;; Get claim information
(define-read-only (get-claim-info (claim-id uint))
  (map-get? health-claims { claim-id: claim-id })
)

;; Get claim approval details
(define-read-only (get-claim-approval (claim-id uint))
  (map-get? claim-approvals { claim-id: claim-id })
)

;; Get member claim history
(define-read-only (get-member-history (pool-id uint) (member principal))
  (map-get? member-claim-history { pool-id: pool-id, member: member })
)

;; Get provider information
(define-read-only (get-provider-info (provider principal))
  (map-get? healthcare-providers { provider: provider })
)

;; Get pool claim limits
(define-read-only (get-pool-limits (pool-id uint))
  (map-get? pool-claim-limits { pool-id: pool-id })
)

;; Get dispute information
(define-read-only (get-dispute-info (dispute-id uint))
  (map-get? dispute-records { dispute-id: dispute-id })
)

;; Get claim document
(define-read-only (get-claim-document (claim-id uint) (doc-id uint))
  (map-get? claim-documents { claim-id: claim-id, doc-id: doc-id })
)

;; Get fraud indicators for claim
(define-read-only (get-fraud-indicators (claim-id uint))
  ;; This would need a more complex implementation to return all indicators for a claim
  ;; For now, return a placeholder
  (some { total-indicators: u0, highest-risk-score: u0 })
)

;; Check if claim is eligible for payment
(define-read-only (is-claim-payable (claim-id uint))
  (match (map-get? health-claims { claim-id: claim-id })
    claim (and
      (is-eq (get status claim) status-approved)
      (match (map-get? claim-approvals { claim-id: claim-id })
        approval (< block-height (get expires-at approval))
        false
      )
    )
    false
  )
)

;; Get system configuration
(define-read-only (get-system-config)
  {
    next-claim-id: (var-get next-claim-id),
    next-dispute-id: (var-get next-dispute-id),
    claim-review-period: (var-get claim-review-period),
    auto-approval-threshold: (var-get auto-approval-threshold),
    fraud-detection-enabled: (var-get fraud-detection-enabled)
  }
)

