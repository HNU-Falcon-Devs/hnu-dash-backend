# M2.6 — Integration QA status

**Snapshot:** 2026-11-17 · **Overall:** OPEN / not pilot-ready · **Part B:** conditionally accepted for the tested online Web–Backend scope

This is one cross-repository status summary, not a new implementation contract. It records the independent Codex QA reports reviewed by the WhiteTree maintainer. Raw local `/tmp/hnu-m26-qa` evidence was reported by the executor but is not retained in this repository; do not treat those paths as durable artifacts or infer tests that were not run.

## Source baselines

| Component | Reviewed `main` commit |
| --- | --- |
| [Web](https://github.com/HNU-Falcon-Devs/hnu-dash-web) | `022acbccbb1f088862f423213ef66140253cf3f0` |
| [Backend](https://github.com/HNU-Falcon-Devs/hnu-dash-backend) | `0b2119cdf3dcbb666603d42a55d4570fb23876f1` |
| [Mobile](https://github.com/HNU-Falcon-Devs/hnu-dash-mobile) | `2dc333bbc7ca05204414e79b76dcc2cf3923f4f1` |

## Completed verification

- **Part A — isolated Backend:** Fresh local Supabase applied all three migrations; database lint found no schema errors; 217/217 pgTAP assertions, six synthetic CSV tests, and checkpoint/freeze, competing OPEN, and scan/revocation concurrency checks passed.
- **Part B — Web–Backend:** Synthetic local Supabase Auth sessions and real Web Server Actions created an organization, draft event and checkpoints, froze a roster, assigned Staff, and activated the event. Membership creation, role changes, deactivation/reactivation, and import confirmation were subsequently exercised against an isolated Backend. Backend checks verified scoped visibility, unauthorized denials, scan `accepted`/`rejected`/`duplicate`, same-UUID replay, conflicting UUID denial, and effective revocation. Repeated OPEN returned documented SQLSTATE `55000` and Web displayed an error without falsely claiming success.
- **CSV component coverage:** 13/13 focused parser/preview tests passed; Web import confirmation persisted one synthetic record, while unauthorized, malformed, and unconfirmed submissions did not.
- **Mobile CI (not independent device QA):** [GitHub run #42571447633](https://github.com/HNU-Falcon-Devs/hnu-dash-mobile/actions/runs/42571447633) passed Flutter tests, Android debug APK build, and SQLCipher native-library verification.
- **Hosted development schema (read-only):** `hnu-dash-dev` was observed to contain the event/Staff/scan migrations and the expected scan RPC. This does **not** attest to live authorization or justify hosted writes.

These tests use **synthetic** students and isolated Auth accounts. Accepted scan receipts are immutable **capture evidence**, not official/finalized attendance.

## Outstanding acceptance

| Boundary | Status / owner |
| --- | --- |
| Actual Flutter app → isolated Backend on Android; camera, encrypted store, retries, account switching, revocation | **Not independently verified** — [Mobile #7](https://github.com/HNU-Falcon-Devs/hnu-dash-mobile/issues/7), next |
| Actual browser CSV file-picker → preview → confirmation and error display | **Blocked by browser access**, despite passing parser and Server Action tests — [Web #16](https://github.com/HNU-Falcon-Devs/hnu-dash-web/issues/16), pre-pilot |
| Real HNU Google OAuth sign-in/callback, restoration and denial | **Not tested**; Part B used local password sessions — [Web #17](https://github.com/HNU-Falcon-Devs/hnu-dash-web/issues/17) |
| Physical HNU ID QR payload, canonical-ID mapping and approval | **Unspecified**; do not infer plain-text physical QR format — [Backend #9](https://github.com/HNU-Falcon-Devs/hnu-dash-backend/issues/9) |
| Offline synchronization, reconciliation, official attendance results, operational privacy/recovery and institutional clearance | **Not implemented / not approved**; separate future milestones, not M2.6 Part B regressions |

## Maintainer decision

**Accept M2.6 Part B conditionally** for its tested authenticated Web–Backend online workflow. Continue **M2.6 Part C** with Mobile independent integration QA; do not re-run previously passed suites without changed code or a specific risk. Keep overall M2.6 and pilot readiness open. A pass in CI or a synthetic Backend RPC test must never be described as physical-device end-to-end validation.


## DASH QA — Local synthetic E2E continuation (2026-12-29)

This dated update records later local synthetic QA evidence and the next bounded qualification target. It does not rewrite the historical M2.6 snapshot above or imply release acceptance.

### Reconciled local evidence

| Area | Baseline | Latest accepted evidence | Boundary / limitation |
| --- | --- | --- | --- |
| Backend local schema | `2d827260a26869e89c85e1f522e29c9e8a901735` | 32 migrations; 24/24 pgTAP suites; 1,544/1,544 assertions | Disposable local database and synthetic fixtures only. |
| Cross-workflow harness | Backend/Web/Mobile local baselines recorded in the S00-QA ledger | 8/8 synthetic functional workflow groups reported PASS, including roster, event preparation, attendance/reconciliation and publication/disputes | Retain the worker's original evidence boundary; not hosted qualification. |
| Web ordinary journeys | `72d29686d27447c8ff9c5e948dab5e80ed88ec72` | 799/799 suite assertions; 13/13 browser journeys; later 6/6 interactive Chrome journeys and DEF-UI-02 4/4 focused journeys | DEF-UI-02 remains an unmerged candidate in parked PR #72; this evidence does not make it part of `main`. |
| Mobile automated tests | `f202d5bf76fd880968fcccb5a7c0225927abe08d` | 291/291 Flutter suite and 13/13 isolated DEF-LOCAL-01 timing regression | DEF-LOCAL-01 is test-only and remains an unmerged candidate in parked PR #49. |
| Physical Android | QA APK on Galaxy A06 | Owner-observed normal hosted sign-in and foreground corroboration PASS | Does not establish local-Backend Mobile E2E or offline attendance capture on-device. |

The six synthetic students and expected Policy-2 outcomes are maintained in the S00-QA evidence ledger. Do not duplicate hosted records or use real student data in local qualification.

### Next bounded QA target

The only targeted gap to reconcile is whether an actual Flutter Mobile client workflow against the disposable local Backend has already been exercised end-to-end. Inspect the retained local E2E-001 through E2E-004 reports and existing harness artifacts first. Do not repeat accepted Web journeys, Backend pgTAP suites or Flutter unit suites without a concrete uncovered boundary.

If the integrated Mobile/local-Backend evidence is absent, qualify the ordinary synthetic Policy-2 flow using the existing disposable harness, existing six fictional students and separate synthetic Head and Staff actors: ordinary Head setup/preview/freeze/open; assigned Staff capture; connected and airplane-mode capture; local persistence through background/force-stop; ordinary `OPEN → SYNCING → FINALIZED` closure, upload/accounting, sealing, reconciliation and finalization. Preserve the canonical expected outcome matrix and accounting totals in the S00-QA ledger. Use normal local authentication and authorization; do not inject privileged sessions, bypass RLS, fabricate actor authority, disable controls, create a new auth stack or modify product code. If an ordinary local authenticated actor/session is unavailable, stop and report the exact prerequisite.

### Governance and exclusions

- Source baselines: Backend `2d827260a26869e89c85e1f522e29c9e8a901735`; Web `72d29686d27447c8ff9c5e948dab5e80ed88ec72`; Mobile `f202d5bf76fd880968fcccb5a7c0225927abe08d`.
- Use only the existing disposable local harness. Preserve canonical checkouts and prior QA artifacts; no code changes are authorized by this QA task.
- No hosted QA organization/roster access or mutation, hosted OAuth, email/invitations, privileged gate enablement, backup/restore, APK rebuild/install, merge or deployment.
- No phone is required for this milestone. Galaxy A06/A16 remain untouched; physical-device local-backend qualification requires a separate decision if later shown necessary.
- Distinguish inspected historical receipts from newly executed checks. Report exact tested revisions, environment, actors/fixtures, actual results, limitations, cleanup and skills actually loaded.
- This is a QA continuation, not product/release acceptance. The S00-QA Notion ledger remains the detailed evidence register; this repository document records only the concise cross-repository summary.


### DASH-QA-LOCAL-ATTENDANCE-001 — completed local functional workflow (2026-12-29, 10:35 PHT)

**Disposition: PASS at the local Dart-controller + disposable Backend + encrypted-store boundary.** Neon Medium's terminal receipt was verified by the QA coordinator; reported 4/4 steps PASS.

- Reconciled E2E-001 through E2E-004 before execution; did not rerun accepted broad suites.
- Target: Nitro disposable local harness, Backend `2d827260`, Mobile `f202d5bf`, Flutter 3.47.9, live local test stack. Flutter test completed in 00:06; all tests passed (one test target reported).
- Two independent synthetic Head and Staff actors used ordinary local authentication. Six fictional roster records; five eligible records frozen; event opened with CP1/CP2/CP3.
- Local Dart client controller captured three connected and four offline unique scans. Two same-device duplicate attempts were suppressed locally; queue was seven queued / zero submitted before sync.
- Suspension/store close and fresh encrypted SQLCipher file/controller reopen preserved all seven claims.
- Head closed to SYNCING; Staff synchronized seven and completed; Head reconciled and finalized.
- Persisted readback: five records — 0001 PRESENT 2/2; 0002 INCOMPLETE 1/2; 0003 PRESENT 2/2; 0004 INCOMPLETE 1/2; 0005 ABSENT 0/2. 0006 excluded. Seven submitted claims; seven canonical winners.
- The ₱250 aggregate was computed from verified frozen rates and prior authoritative E2E-001 evidence. This run's readback confirmed persisted count and required checkpoint coverage, **not** an independent aggregate assessment query.
- Worker reports disposable stack torn down and pre-existing local stacks preserved. Codey inspected canonical working-tree status: no canonical edits or commits; no harness files evidenced in canonical trees.
- Worker reports loading upstream TDD, debugging-and-error-recovery, incremental-implementation, code-review-and-quality, integration-qa/browser-qa and Ponytail FULL. Context remaining 12.9%, above reset threshold; no reset.

**Limitations:** No Android emulator was installed. Capture and persistence used the local Dart client controller and SQLCipher store reopen, not an Android runtime. Actual camera scanning, OS force-stop behavior and Android Keystore remain unverified. Galaxy A06 Google login was separately PASS; no device or hosted action occurred.

Same-device duplicates were locally suppressed before submission, explaining seven submitted claims/seven winners rather than the provisional nine-claim expectation. This is expected observed behavior, not a reconciliation failure.

**QA decision:** Sufficient evidence to close local synthetic functional MVP QA for the tested workflow. No further local QA, repeated suites, APK build/install, phone/emulator work or implementation is recommended. Android-runtime-specific camera/process-termination/Keystore qualification is a separate optional boundary requiring a separate owner decision; it does not invalidate this local PASS.

This does not establish hosted QA, physical Android acceptance, production readiness or release/deployment approval. Hosted QA organization/roster and A06 login remained untouched. No real student data, credentials, access-control bypass, product-code changes, commits, merge or deployment.
