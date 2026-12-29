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


## Owner decision — local QA closure and MVP release preparation (2026-12-29, 10:43:02 PHT)

EkzD selected **“Accept local QA and prepare release requirements.”** Close `DASH-QA-LOCAL-ATTENDANCE-001` as **PASS at its tested local functional boundary**. Defer physical Android camera, OS force-stop and Keystore qualification to a separate milestone. Do not repeat accepted local suites or treat this PASS as hosted, device or production acceptance.

### Read-only release snapshot

- Source `main`: Web `72d29686d27447c8ff9c5e948dab5e80ed88ec72`; Backend `2d827260a26869e89c85e1f522e29c9e8a901735`; Mobile `f202d5bf76fd880968fcccb5a7c0225927abe08d`.
- Web PR #72 remains draft/open at `a211661e85add317b4348fe52e5223ec021056d5`; Web validation and Vercel Preview Comments PASS; preview deployment READY. No review submissions; merge blocked by review requirement.
- Mobile PR #49 remains draft/open at `720daf5fffc4a0fdb4003d8ecd2eda56f7846fcc`; Development unsigned release and Repository integrity PASS. No review submissions; merge blocked by review requirement.
- Web production-target deployment is READY on dev project's current `main` (`72d29686`); PR #72 preview is separate and not production.
- Supabase `hnu-dash-dev` is ACTIVE_HEALTHY, PostgreSQL 17.11, with 32 migrations recorded. Health issues: none reported.
- Documentation PR #64 remains draft/open; latest documentation CI was IN_PROGRESS when checked.

### Genuine release requirements

1. **Normal repository governance:** preserve #72/#49 as drafts while review-request authorization remains withdrawn. When the owner reopens integration: author marks Ready, request legitimate required CODEOWNER/independent review, obtain approval on exact heads, confirm CI, then seek separate exact-SHA merge authorization. No bypass. PR #64 is documentation-only and follows normal governance.
2. **Production environment:** current evidence is a development project and dev deployment, not a separately qualified production environment. Responsible owner/operator must identify production projects/domains, environment configuration, OAuth redirects, migration plan and rollback approach before any production deployment.
3. **Hosted Policy 2 QA:** no hosted event was created; Backend gate remains closed and no sanctioned operator enablement procedure was found. Backend owner/operator must identify a documented, approved, least-privilege process for the dedicated synthetic QA organization. No private configuration edits, privileged SQL or access-control bypass.
4. **Separate Staff actor:** owner must identify/consent to a second test identity; assign through ordinary authorized UI. Sending invitation email needs separate explicit approval.
5. **Security sign-off:** current Supabase linter reports one anon-executable SECURITY DEFINER function (`check_alpha_request()`), 124 authenticated-executable SECURITY DEFINER functions, and leaked-password protection disabled. The Backend migration explicitly grants the pre-auth request-gate function to anon/authenticated; review intent and deployment context, do not blindly revoke. Backend owner must classify the function grants and decide password protection based on supported auth methods before production. No settings/grants changed.
6. **Recovery:** AUTH-01A/01B hosted backup/restore remains deferred and unverified. Before real student data/pilot, separately authorize encrypted backup storage, retention/disposal and isolated restore qualification.
7. **Android release:** current QA APK is debug-signed and Mobile CI's release job is development-unsigned. Before live Android distribution, qualify camera/offline/process-death/Keystore on a physical device and produce a properly signed production artifact using protected signing material. Physical QA is deferred, not passed.
8. **Clearance/settlement:** natural post-grace clearance/settlement UI remains unqualified. If included in MVP, qualify through ordinary supported lifecycle timing and roles; do not use altered-time fixtures or disabled controls. If excluded, explicitly record it as a non-goal.

### Deferable polish

- DEF-UI-01 secondary-page heading consistency (low priority).
- Invitation dropdown first-100-per-event-family limitation (known ordinary UX limit).
- Further visual redesign and nonessential polish.

### Work/authorization boundary

Read-only evidence maintenance and release planning may continue independently. Production configuration, hosted fixture/event/role writes, invitation emails, security setting/grant changes, backup/restore, device operations, PR ready/review requests, merges, production signing setup and deployments each require their applicable explicit owner/operator authorization.

**Recommended next practical step:** no new broad QA mission. Ask the Backend owner/operator for the sanctioned Policy 2 QA procedure and have the owner identify a consenting Staff test actor. Keep application PRs parked until repository review is explicitly reopened. Future implementation: Neon Medium with relevant pinned upstream skills preferred over equivalent Armory skills, plus Ponytail. Sol Medium is reserved for substantial milestone-level independent acceptance.


## Owner confirmation — hosted dev QA actors and normal PR integration (2026-12-29, 10:55:56–11:00:31 PHT)

**Owner accepted the sequence** hosted development QA → normal PR integration → physical runtime and production preparation at 10:55:56 PHT.

At 11:00:31 PHT the owner confirmed:
- His own existing account is the intended Backend/Admin operator.
- His girlfriend consents to act as the separate Staff tester and must authenticate independently using her actual eligible HNU identity.
- The existing isolated QA organization and its six synthetic students are already ready. Preserve these fixtures; do not create another organization, student set, account, or unrelated record.

### Exact beneficiary scope and minimum ordinary workflow

Only the existing isolated QA organization `qa-dash-isolated`, its existing six synthetic students (`QA-DASH-0001`–`QA-DASH-0006`), the owner's existing Backend/Admin account, and one separate consenting Staff tester. No real student data, other organizations, extra memberships, account creation by the operator, credential sharing, or invitations unless the ordinary app workflow explicitly requires one and the owner separately authorizes it.

1. Owner signs in independently with his existing account and verifies the isolated QA organization in the ordinary app.
2. Staff tester signs in independently with her existing eligible HNU identity; she controls her own authentication and credentials.
3. Owner uses the ordinary organization-member UI to assign that already-authenticated identity the Staff role in this QA organization only. Verify role and organization scope through ordinary app reads.
4. Only after both actors are independently authenticated and the ordinary Staff assignment is visible, attempt normal app event creation for one synthetic QA event using the existing six students.

### Operator-only Policy 2 gate — unresolved Backend decision

Earlier read-only Backend preflight found hosted Policy 2 creation gated by private organization allowlists (`offline_b1_private.entry_enabled_organizations` and `a2_enabled_organizations`) and found no documented designated-operator procedure. The owner's Backend/Admin identity is now confirmed as the intended operator, but that does not establish that the ordinary Admin UI exposes the required operator action or authorize private-table edits, privileged SQL, service-role access, or a bypass.

If ordinary app event creation still reports the operator gate, stop before event creation and ask the Backend maintainer/authorized platform operator to identify the existing documented operator-only procedure for enabling Policy 2 for **only** `qa-dash-isolated`. If no such procedure exists, the responsible Backend owner must decide whether to define a narrow, auditable, least-privilege operator workflow; any implementation/configuration change needs its own explicit authorization and review. Do not improvise a database mutation or weaken the gate.

No hosted role assignment, event creation, invitation, private configuration edit, device action, or other hosted write was performed in this coordination step. Physical camera/process-death/Keystore testing remains deferred until a synthetic event can be created legitimately.

### Normal PR integration — owner intent and governance blocker

Owner wants Web #72 and Mobile #49 integrated as soon as normal repository requirements permit. Latest read-only check: both remain unchanged open drafts at their previously accepted heads; all two required checks succeeded on each exact head; neither has a submitted review. No reviewer request was made.

Both repositories' current `.github/CODEOWNERS` files contain only `* @Syris-EkzD`; the PR author is also the sole CODEOWNER. The author cannot approve their own PR. Thus normal CODEOWNER approval cannot be satisfied by the current owner/author alone. Do not bypass or change branch rules. Practical prerequisite: nominate an independent eligible reviewer and establish them as an additional CODEOWNER through a separately authored, normally reviewed governance change (the current owner can review that separate change as existing CODEOWNER). Once it lands, the independent CODEOWNER can review the exact existing PR heads. Then proceed through Ready-for-review, required checks/review, and separate owner merge authorization. No PR state, branch rule, review request, merge, or deployment was changed here.

### Armory procedure check

Checked current private `Syris-EkzD/WhiteTree-Armory` main, `AGENTS.md`, and relevant `backend-contracts`, `integration-qa`, and `pr-review` skills. Apply read-only-by-default trust-boundary and actor-scope checks; separate inspected CI from live acceptance; stop at undocumented privilege policy; preserve repository-specific review gates. Armory guidance does not grant permissions or override target repository governance.
